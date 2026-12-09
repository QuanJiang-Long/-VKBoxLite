--[[
iot/vkboxlite_link.lua —— $vkbox/v1 接入层（MQTT 会话 + 协议动作）

跟 iot/vkboxlite.lua 的分工：
  vkboxlite.lua       纯编解码，不碰网络、不碰 flash，PC 上可直接单测；
  vkboxlite_link.lua  会话/重连/下行分发/回执投递，把"要发什么"交给 vkboxlite 拼。

配对（claim/prepare/activate）不在这里：那是 HTTPS，PC 工具做更合适。
设备只认一份【已写进 fskv 的绑定凭据】，由 W:BIND 下发（见 svc/cmd.lua）。
凭据存 k=v 文本而不是 JSON —— 少一次 json.decode，也多一层可读性。

config.apply 的内存策略（跟 W:CBEGIN 保存大配置同一条思路）：
  1. 下行帧先入 S.frame，任务里再处理（不在库回调里做落盘）；
  2. 认出是 config.apply → **先销毁 MQTT client**（实测 mqtt.create 常驻 ~20.5KB）
     → GC → 再调注入的 on_apply 落盘；
  3. 回执不进队列丢内存，塞进 S.pending_result，**回连后第一件事补发**。
  为什么敢断连：保存窗口本来就要重启轮询，平台看到的是"掉线 1~3 秒"，
  比"保存到一半 OOM 重启"好得多；QoS1 重复投递用 last_apply_id 幂等挡掉。

注入点（iot.lua 启动时接）：
  M.on_apply(parsed) -> ok, err, revision
     实现方负责：切 platform 档、腾内存、落盘、重启轮询。
]]

local util = require "util"
local vkboxlite = require "iot/vkboxlite"

local log = util.log()
local M = {}

-- ============================================================
-- 预留块(downlink reserve) —— 平台下发的 11KB 报文进不来的解法
-- ============================================================
-- 背景(真机 2026-12-04, platform 档):
--   池 307192, 已用 261256, 空闲 45936 —— 但 11KB 的 config.apply 报文
--   申请不到: "E/mem memory allocation failed total 307192, used 261256,
--   alloc 10308"。因为 LuatOS 的分配器【不合并相邻空闲块】: 空闲的 46KB
--   全是碎块, 最大的一块不到 10KB。
-- 办法: 开机时(池子还干净, 能拿到连续大块)先【占住】一块空间, 需要时放掉 ——
--   放掉之后, 池里就有了一块确定的大空间, 报文进得来。
--   放着不管就一直被占着, 别的分配也拿不到, 所以要挑时机放。
-- 什么时候放: 连上平台、且【没有正在处理的下行】时(run_once 的空闲分支)。
--   为什么不能"收到之前才放": 下行是平台随时推的(用户在网页上点"下发配置"),
--   没有"之前"可言 —— 所以连上之后就该把空间备好。
-- 放掉之后不再占回来: 占了它就又没了, 而下行随时会来。
-- ⚠️ 2026-12-04: 20480 -> 32768 -> 40960。真机实测: 放掉之后那一次连续块
--   只剩 16~20KB(被别的分配吃掉), 自检一次拼包要 10.4KB 连续 + 60 段
--   property(约 10KB), 16KB 太紧; 40KB 留够余量。
--   ⚠️ 也别更大: 稳态下(60 点配置已落盘)池子的最大连续块稳定在 10240,
--   预留块再大也换不来更大的连续块 —— 碎片化是稳态, 不是"被吃光"。
local RESERVE_N = 40960
local reserve, reserve_n = nil, 0
local last_refresh = 0

local function reserve_take(n)
    if reserve then return true, reserve_n end
    n = tonumber(n) or RESERVE_N
    local ok, s = pcall(string.rep, "R", n)
    if ok and type(s) == "string" and #s == n then
        reserve, reserve_n = s, n
        return true, n
    end
    return false, 0
end

local function reserve_release()
    if not reserve then return false end
    reserve, reserve_n = nil, 0
    collectgarbage("collect")
    return true
end

-- 空洞自愈: 池子里那块"干净的大空间"会被运行时慢慢吃掉(遥测/状态/回执
--   的字符串, 一次几 KB)。
-- ⚠️ 2026-12-04: 原来的做法是"重新占一块再放掉"(想换一块干净的出来) ——
--   实测这是【帮倒忙】: 分配器是首次适配, "占一块"会从当前最大的那个洞里
--   挖走一块(32768→24576→16384→12288→8192 一路往下试, 每 60 秒试一轮),
--   于是每分钟把最大连续块啃小一档(真机: 24576 → 16384)。现在只【放掉】,
--   不再主动去占 —— 池子碎了就碎了, 至少不会自己把最大的洞也毁掉。
local function reserve_refresh()
    local t = os.time()
    if last_refresh and t - last_refresh < 60 then return end
    last_refresh = t
    -- 放掉(开机占的那块): 平台随时可能推 config.apply, 那 11KB 报文
    --   要有一块确定的大空间进得来。
    reserve_release()
end

-- 占预留块。⚠️ 2026-12-07: 原来在【模块加载时】就占 —— 而 platform 档启动时,
--   iot.set_manual 会先 require 本模块, 紧接着就要造 node.register 的报文
--   (payload 8KB + 信封 8KB + 配置解码 24KB 的零散分配)。预留块先占走 40KB,
--   造报文就更容易撞上"没有连续大块"。现在改成【start() 时才占】:
--   set_manual 先造报文(池子最干净), pull_start 再 start() 占块、连平台。
local function reserve_boot_take()
    local ok, n = reserve_take(RESERVE_N)
    if ok then
        log.info("vkboxlite", "预留块", n, "B 已占(下行报文进不来时的落点)")
    end
end

-- 实验/现场用: W:RESERVE=<n> (0 = 放掉)
function M.reserve_cmd(n)
    n = tonumber(n) or 0
    local what
    if n <= 0 then
        what = reserve_release() and "released" or "none"
    else
        local ok, got = reserve_take(n)
        what = ok and ("taken:" .. tostring(got)) or "failed"
    end
    local st = { "held=" .. tostring(reserve_n) }
    local rtos = util.try("rtos")
    if rtos then
        local ok, total, used = pcall(rtos.meminfo, "lua")
        if ok and type(total) == "number" then
            st[#st + 1] = string.format("lua:%d/%d", used, total)
        end
    end
    return "RET:RESERVE=" .. what .. " " .. table.concat(st, " ")
end

-- 依赖（单测可注入；设备上走 util.try）
local D = {}
function M._set_deps(t)
    for k, v in pairs(t or {}) do D[k] = v end
end
local function dep(k, name)
    local v = D[k]
    if v ~= nil then return v end
    return util.try(name)
end
local function now()
    local f = D.now
    if f then return f() end
    return os.time()
end

-- 2020-09-13。开机时 RTC 还停在 2000-01-01(NTP 2.3s 才对时), 那个时间签出来的
--   信封平台一律不认 —— 签帧/发帧前都用它挡一道。
local CLOCK_MIN = 1600000000

-- b.revision 存的是内容版本: 可能是数字, 也可能是 8 位十六进制串(rev(rows))。
--   直接 tonumber 前者没问题, 后者在十进制下解析不出来 —— 兜一次 16 进制。
--   (2026-12-08: 之前 config.report 的 actualRevision 一直是 0, 就是这个原因。)
local function actual_rev(b)
    local v = b and b.revision
    if type(v) == "number" then return math.floor(v) end
    if type(v) == "string" then
        local n = tonumber(v) or tonumber(v, 16)
        if n then return math.floor(n) end
    end
    return 0
end

local S = {
    want = false, task = nil, cli = nil,
    connected = false, subscribed = false,
    backoff = 1, tries = 0,
    bind = nil,
    last_err = nil,
    rx = 0, tx = 0, applied = 0, failed = 0,
    last_apply_id = nil, last_apply_res = nil,
    pending_result = nil,   -- {topic, payload} 回连后补发
    frame = nil,            -- {topic, payload} 下行暂存
    need_report = false,
    -- ⚠️ 2026-12-07: 最后一条下行帧的"它到底是什么"。平台除了 config.apply
    --   还会发别的命令(那次"语义覆盖"帧到了设备, 却被 ignore 分支静默吞掉,
    --   现场只能靠 rx 计数猜"收到了但没受理", 花了很久才定位)。留三格给
    --   R:BIND 读, 下次一眼看得出 operation / 长度 / 报文头。
    last_op = nil, last_op_len = 0, last_op_head = nil,
    apply_tried = false,    -- 这一轮跑过落盘(成不成都算), _run 里据此回收
}
M.S = S

-- ============================================================
-- 1. 绑定凭据存储（fskv k=v 文本）
-- ============================================================

local K_BIND = "vb_bind"
local ORDER = {
    "host", "port", "ssl", "clientId", "username", "password",
    "bindingId", "nodeKey", "credVer", "nodeSn", "slave", "revision", "appliedVersion",
}
local NUMK = { port = true, credVer = true, appliedVersion = true, slave = true }
local BOOLK = { ssl = true }

local function kv()
    local f = D.fskv
    if f ~= nil then return f end
    return util.try("fskv")
end

function M.save_binding(t)
    if type(t) ~= "table" then return false, "not table" end
    local out = {}
    for _, k in ipairs(ORDER) do
        local v = t[k]
        if v ~= nil and v ~= "" then
            if BOOLK[k] then v = (v == true or v == "1" or v == "true") and "1" or "0" end
            out[#out + 1] = k .. "=" .. tostring(v)
        end
    end
    local s = table.concat(out, "\n")
    if #s > 1800 then return false, "binding too large" end
    local f = kv()
    if not f then return false, "no fskv" end
    local ok, ret = pcall(f.set, K_BIND, s)
    if not ok or ret == false then
        log.warn("vkboxlite", "fskv.set binding failed:", tostring(ret))
        return false, "fskv.set failed"
    end
    if f.save then pcall(f.save) end
    S.bind = t
    return true
end

function M.load_binding(force)
    if S.bind and not force then return S.bind end
    local f = kv()
    if not f then return nil end
    local ok, s = pcall(f.get, K_BIND)
    if not ok or type(s) ~= "string" or s == "" then return nil end
    local t = {}
    for k, v in s:gmatch("([%w_]+)=([^\r\n]*)") do
        if BOOLK[k] then
            t[k] = (v == "1" or v == "true")
        elseif NUMK[k] then
            t[k] = tonumber(v)
        else
            t[k] = v
        end
    end
    if not t.bindingId or t.bindingId == "" then return nil end
    S.bind = t
    return t
end

function M.clear_binding()
    local f = kv()
    if f then
        pcall(f.set, K_BIND, "")
        if f.save then pcall(f.save) end
    end
    S.bind = nil
    return true
end

-- W:BIND 用：从工具下发的一份凭据。缺关键字段一律拒，别把半份写进 flash
function M.set_binding(t)
    if type(t) ~= "table" then return false, "not table" end
    -- 兼容 .local/pair_*.json 的字段名(secret/credentialVersion/url)
    if (not t.password or t.password == "") and t.secret then t.password = t.secret end
    if (not t.username or t.username == "") and t.user then t.username = t.user end
    if not t.credVer and t.credentialVersion then t.credVer = t.credentialVersion end
    if (not t.clientId or t.clientId == "") and t.client_id then t.clientId = t.client_id end
    -- 只有 url 时从 url 里取 host；平台实测走 1883 明文, 端口缺省 1883
    if (not t.host or t.host == "") and t.url then
        local h, p = tostring(t.url):match("^%a+://([^/:]+):?(%d*)")
        if h and h ~= "" then t.host = h end
        if p and p ~= "" then t.port = tonumber(p) end
    end
    if not t.port or t.port == "" then t.port = 1883 end
    for _, k in ipairs({ "host", "port", "clientId", "bindingId", "nodeKey" }) do
        if t[k] == nil or t[k] == "" then return false, "missing " .. k end
    end
    t.port = tonumber(t.port)
    if not t.port or t.port < 1 or t.port > 65535 then return false, "bad port" end
    t.credVer = tonumber(t.credVer) or 1
    t.ssl = (t.ssl == true or t.ssl == 1 or t.ssl == "1" or t.ssl == "true")
    local ok, err = M.save_binding(t)
    if not ok then return false, err end
    M.kick()   -- 换绑必须重建连接
    return true
end

-- ============================================================
-- 2. topic / 下行处理
-- ============================================================

-- topic 拼装放在 M.status() 前面 —— status 要把现役 topic 一并报给前端
--   (老那套 /sys/thing/... 的 U1~U7/D1~D4 平台侧暂时用不了, 已摘掉;
--    平台档的收发全在这几条 $vkbox/v1 上, 前端得看得到真值)。
local function topics(b)
    local ver = b.credVer or 1
    return {
        cmd = vkboxlite.topic(b.bindingId, ver, "command"),
        resp = vkboxlite.topic(b.bindingId, ver, "response"),
        result = vkboxlite.topic(b.bindingId, ver, "result"),
        tele = vkboxlite.topic(b.bindingId, ver, "telemetry", b.nodeKey),
        request = vkboxlite.topic(b.bindingId, ver, "request"),
    }
end
M.topics = topics

function M.status()
    local b = M.load_binding() or {}
    return {
        paired = (b.bindingId ~= nil),
        bindingId = b.bindingId, clientId = b.clientId,
        nodeKey = b.nodeKey, nodeSn = b.nodeSn,
        host = b.host, port = b.port, ssl = b.ssl,
        credVer = tonumber(b.credVer) or 1,
        revision = tonumber(b.revision) or 0,
        appliedVersion = tonumber(b.appliedVersion) or 0,
        -- 2026-12-08: RPC 应答面(response)的诊断值。现场"平台到底认没认"
        --   看这几个, 不用再去平台后台翻:
        --   last_rpc/last_rpc_status/last_rpc_code = 最后一条应答
        --   desired_version = 平台要的版本(和 appliedVersion 不等 = 设备落后)
        --   reported_rev = 平台记录到的我们的内容版本
        last_rpc = S.last_rpc, last_rpc_status = S.last_rpc_status, last_rpc_code = S.last_rpc_code,
        desired_version = S.desired_version, reported_rev = S.reported_rev,
        connected = S.connected, subscribed = S.subscribed,
        tries = S.tries, last_err = S.last_err,
        rx = S.rx, tx = S.tx, applied = S.applied, failed = S.failed,
        -- 最后一条下行帧是什么(不认的命令也记): 现场不用再靠 rx 猜
        last_op = S.last_op, last_op_len = S.last_op_len, last_op_head = S.last_op_head,
        -- 现役 topic ($vkbox/v1): 前端「平台绑定」面板显示它们
        topics = (b.bindingId ~= nil) and topics(b) or nil,
    }
end

-- 应用一份 config.apply。on_apply 由 iot.lua 注入（落盘 + 重启轮询）
function M.apply(b, parsed, reqId)
    local ok, err, rev
    local h = S.on_apply
    if h then
        local pok, a1, a2, a3 = pcall(h, parsed)
        if pok then
            ok, err, rev = a1, a2, a3
        else
            ok, err = false, tostring(a1)
        end
    else
        ok, err = false, "no apply handler"
    end

    local ctx = {
        requestId = reqId or "",
        bindingId = b.bindingId,
        credentialVersion = b.credVer or 1,
    }
    local res
    if ok then
        S.applied = S.applied + 1
        rev = tonumber(rev) or 0
        res = vkboxlite.result(ctx, {
            status = "applied", code = "OK",
            appliedVersion = parsed.targetVersion,
            actualRevision = rev,
        })
        b.appliedVersion = parsed.targetVersion
        b.revision = rev
        pcall(M.save_binding, b)
    else
        S.failed = S.failed + 1
        res = vkboxlite.result(ctx, {
            status = "failed", code = "APPLY_FAILED",
            appliedVersion = tonumber(b.appliedVersion) or 0,
            actualRevision = actual_rev(b),
            detail = tostring(err),
        })
        log.warn("vkboxlite", "config.apply failed:", tostring(err))
    end
    S.last_apply_id = reqId
    S.last_apply_res = res
    return res
end

-- 处理一条下行帧。返回 (out_topic, out_payload, action)；不用回时返回 nil
-- holder(可选) = 调用方那张 {topic, payload} 表: 解析完我们会把它的 payload
--   置 nil, 免得 11KB 原文在落盘那一步还挂在调用方手里(见下面那段注释)。
function M.on_frame(topic, payload, holder)
    if type(topic) ~= "string" or type(payload) ~= "string" or payload == "" then
        return nil, nil, "bad"
    end
    local b = M.load_binding()
    if not b or not b.bindingId then return nil, nil, "unbound" end
    local t = topics(b)

    -- 2026-12-08: response 面 = 平台对我们 RPC 的应答(config.report / node.register
    --   / receipt.query)。只记录、不回帧 —— 但这条记录是"平台到底认没认"的唯一
    --   证据: status/code + desiredVersion + lastTelemetryAt 全在这里。
    if topic == t.resp then
        S.rx = S.rx + 1
        local op = payload:match('"operation"%s*:%s*"([%w%.%-_]+)"')
        local st = payload:match('"status"%s*:%s*"([%w_]+)"')
        local code = payload:match('"code"%s*:%s*"([%w_]+)"')
        local dv = tonumber(payload:match('"desiredVersion"%s*:%s*(%d+)'))
        local dg = tonumber(payload:match('"desiredGeneration"%s*:%s*(%d+)'))
        local rr = tonumber(payload:match('"reportedRevision"%s*:%s*(%-?%d+)'))
        local lm = payload:find('"locallyModified"%s*:%s*true') ~= nil
        local lt = tonumber(payload:match('"lastTelemetryAt"%s*:%s*(%d+)'))
        S.last_rpc, S.last_rpc_status, S.last_rpc_code = op, st, code
        if dv then S.desired_version = dv end
        if dg then S.desired_gen = dg end
        if rr then S.reported_rev = rr end
        local parts = { "RPC 应答 op=" .. tostring(op), "status=" .. tostring(st),
            "code=" .. tostring(code) }
        if dv then parts[#parts + 1] = "desiredVersion=" .. dv end
        if dg then parts[#parts + 1] = "desiredGeneration=" .. dg end
        if lm then parts[#parts + 1] = "locallyModified=true(设备报的版本和平台要的不一致)" end
        if lt then parts[#parts + 1] = "平台已收数 lastTelemetryAt=" .. lt end
        log.info("vkboxlite", table.concat(parts, " "))
        -- 2026-12-08: 被拒时把应答原文打出来 —— 平台的 code 只有 INVALID_MESSAGE
        --   这种粗标签, 真正原因(哪个字段/哪条消息)只在报文里。
        if st ~= "applied" then
            log.warn("vkboxlite", "应答全文(" .. #payload .. "B): " .. payload:sub(1, 240))
        end
        return nil, nil, "resp"
    end

    -- 只认 command 面：可能是 .../command 或 .../command/<nodeKey>
    if topic ~= t.cmd and topic:sub(1, #t.cmd + 1) ~= t.cmd .. "/" then
        return nil, nil, "topic"
    end
    S.rx = S.rx + 1

    local op = payload:match('"operation"%s*:%s*"([%w%.%-_]+)"')
    local reqId = payload:match('"requestId"%s*:%s*"([^"]*)"')

    -- 记下这一帧是什么(不管受不受理): 现场只靠 rx 计数猜不出"收到但没认"。
    S.last_op = op or "(无 operation 字段)"
    S.last_op_len = #payload
    S.last_op_head = payload:sub(1, 160)

    if op == "config.apply" then
        -- QoS1 重投：同一个 requestId 不再落第二遍盘，直接回上次结果
        if reqId and reqId == S.last_apply_id and S.last_apply_res then
            return t.result, S.last_apply_res, "dup"
        end
        local parsed, perr = vkboxlite.parse_config_apply(payload)
        -- ⚠️ 2026-12-07: 解析完立刻把 11KB 原文放掉 —— 自己这份 + 调用方
        --   holder 那份。落盘那一步是整条链最紧的地方(第二次下发真机就是
        --   在这里 `alloc 1184` 失败 → Lua VM exit, 连 pcall 都接不住)。
        payload = nil
        if holder then holder.payload = nil end
        -- 缓存的注册报文(8KB)这趟用不上, 落盘后反正要按新点表重造: 先放掉。
        M.invalidate_node_register()
        if not parsed then
            S.failed = S.failed + 1
            return t.result, vkboxlite.result({
                requestId = reqId or "", bindingId = b.bindingId,
                credentialVersion = b.credVer or 1,
            }, {
                status = "failed", code = "INVALID_CONFIG",
                appliedVersion = tonumber(b.appliedVersion) or 0,
                actualRevision = actual_rev(b),
                detail = tostring(perr),
            }), "invalid"
        end
        return t.result, M.apply(b, parsed, reqId), "apply"
    end

    if op == "config.get" then
        S.need_report = true
        return t.request, M.report_frame(b), "report"
    end

    if op == "semantic.apply" then
        -- 平台侧的【显示语义】覆盖。2026-12-07 真机原文:
        --   {"operation":"semantic.apply","payload":{"generation":0,
        --    "items":[{"nodeKey":"nk-1","points":[{"id":"A1","label":"A1","unit":""},…60 个]}]}}
        -- ⚠️ 设备侧【不需要改任何东西】, 这一帧只回执:
        --   · 我们的遥测只发 id + value + sampledAt + quality(见 vkboxlite.telemetry),
        --     label/unit 是平台自己的显示数据, 设备上没有用武之地;
        --   · 更不能拿 label 去改 row.name —— node.register 是拿 row.name 当 id
        --     报的, 改了就把下一次注册的点 id 改了, 反而把平台的点映射搞坏。
        --   所以"applied"的含义就是"收到, 无需设备侧变更"。
        local gen = tonumber(payload:match('"generation"%s*:%s*(%-?%d+)')) or 0
        S.semantic_n = (S.semantic_n or 0) + 1
        log.info("vkboxlite", "semantic.apply 回执(设备侧无需变更) gen=" .. tostring(gen)
            .. " n=" .. tostring(S.semantic_n))
        return t.result, vkboxlite.result({
            requestId = reqId or "", bindingId = b.bindingId,
            credentialVersion = b.credVer or 1, operation = "semantic.apply",
        }, {
            status = "applied", code = "OK",
            appliedVersion = tonumber(b.appliedVersion) or 0,
            actualRevision = actual_rev(b),
            generation = gen,
        }), "semantic"
    end

    -- 不认的命令: 以前这里一声不吭 —— 平台发了什么、为什么没反应, 现场
    --   只能从 rx 计数反推(2026-12-07 那帧"语义覆盖"就是这么拖住的)。
    --   现在不但记 last_op(给 R:BIND), 还把【全文】按 512B 一段打进日志:
    --   R:BIND 只给前 160 字节, 而不认的命令恰恰要看到全文才知道该怎么接
    --   (2026-12-07 现场就是因为拿不到全文, 只能靠 PC 抢连接抓包, 抢不过)。
    log.warn("vkboxlite", "下行帧未受理 op=" .. tostring(S.last_op)
        .. " len=" .. tostring(S.last_op_len) .. " head=" .. tostring(S.last_op_head))
    local n = #payload
    local i = 1
    while i <= n do
        log.warn("vkboxlite", string.format("未受理帧全文[%d-%d/%d] %s",
            i, math.min(i + 511, n), n, payload:sub(i, i + 511)))
        i = i + 512
    end
    return nil, nil, "ignore"
end

function M.report_frame(b)
    return vkboxlite.envelope("config.report", {
        bindingId = b.bindingId, credentialVersion = b.credVer or 1, now = now(),
    }, vkboxlite.payload_config_report({
        -- 2026-12-08 实测: 平台拿 appliedVersion 和它的 desiredVersion 比 ——
        --   相等就是"已同步"(locallyModified=false), 不等就是设备侧有本地改动。
        --   所以这里报的是【上次应用中平台下发的 targetVersion】。
        appliedVersion = tonumber(b.appliedVersion) or 0,
        -- actualRevision = 我们自己的内容版本(平台只存着当下一次下发的 base)
        --   b.revision 是 8 位十六进制串, tonumber 默认按十进制解析不出来,
        --   所以再按 16 进制兜一次(否则永远报 0)。
        actualRevision = actual_rev(b),
        generation = tonumber(b.generation) or 0,
    }))
end

-- ============================================================
-- 3. MQTT 会话
-- ============================================================

local function destroy()
    if S.cli then
        pcall(function() S.cli:autoreconn(false) end)
        pcall(function() S.cli:disconnect() end)
        pcall(function() S.cli:close() end)
        S.cli = nil
    end
    S.connected, S.subscribed = false, false
    collectgarbage("collect")
end
M._destroy = destroy

local function on_event(cli, event, data, payload)
    if event == "conack" then
        S.connected = true
        S.tries = 0
        S.backoff = 1
        S.last_err = nil
        local b = M.load_binding()
        if b then
            local t = topics(b)
            local ok, err = pcall(function() cli:subscribe(t.cmd, 1) end)
            S.subscribed = ok and true or false
            if not ok then log.warn("vkboxlite", "subscribe(cmd) fail:", tostring(err)) end
            -- ⚠️ 2026-12-08: 必须同时订 response —— 平台的 RPC 应答(config.report /
            --   node.register / receipt.query)全在这条主题上。以前只订 command,
            --   应答全丢, 于是"平台到底认没认"只能靠猜(那 4 轮换形状的由来)。
            local ok2, err2 = pcall(function() cli:subscribe(t.resp, 1) end)
            if not ok2 then log.warn("vkboxlite", "subscribe(resp) fail:", tostring(err2)) end
        end
        local sys = dep("sys", "sys")
        if sys and sys.publish then pcall(sys.publish, "vkboxlite_up") end
    elseif event == "recv" then
        S.frame = { topic = data, payload = payload }
        local sys = dep("sys", "sys")
        if sys and sys.publish then pcall(sys.publish, "vkboxlite_rx") end
    elseif event == "disconnect" or event == "error" then
        S.connected, S.subscribed = false, false
        S.last_err = tostring(data)
        -- 给会话循环一个明确的失败判据（跟旧 iot 一样：这里不 close，
        -- 由循环统一 destroy，避免在库回调里拆自己的 socket）
    end
end

local function open_session(b)
    -- ⚠️ 2026-12-07: 建链就把预留块放掉 —— 下行报文只可能在连上之后来,
    --   而"连上"这一刻设备侧正忙着(第一拍要发 node.register, 那一下要几十 KB
    --   的零散分配)。预留块还占着的时候第一拍就 OOM(真机: alloc 8101),
    --   node.register 一次性丢了 → 平台接管时 takenOver=0 → 平台不下发。
    --   放掉之后池里就有了一块 40KB 的连续空间, 第一拍和下行报文都能用。
    reserve_release()
    local mqtt = dep("mqtt", "mqtt")
    if not mqtt or type(mqtt.create) ~= "function" then
        return false, "mqtt 库不可用"
    end
    collectgarbage("collect")
    local ok, cli = pcall(mqtt.create, nil, b.host, b.port, b.ssl and true or false)
    if not ok or not cli then return false, "mqtt.create 失败: " .. tostring(cli) end
    S.cli = cli
    S.connected, S.subscribed = false, false
    S.receipt_asked = false   -- 每次连上问一次 receipt.query
    -- cleanSession=false：掉线重连期间平台的重投还能收到
    pcall(function() cli:auth(b.clientId, b.username, b.password, false) end)
    pcall(function() cli:keepalive(60) end)
    pcall(function() cli:autoreconn(false) end)
    if not pcall(cli.on, cli, on_event) then
        destroy()
        return false, "cli.on 失败"
    end
    if not pcall(cli.connect, cli) then
        destroy()
        return false, "connect 失败"
    end
    return true
end

local function publish(cli, topic, payload)
    if not cli or not topic or not payload then return false end
    local ok = pcall(function() cli:publish(topic, payload, 1) end)
    if ok then
        S.tx = S.tx + 1
        -- 2026-12-08: 现场排"平台拒了哪一帧"时, 光有"已发"没用。记一条短的:
        --   pub <topic 末段> <字节> <payload 段头 110 字>
        --   config.report 能看到 actualRevision/appliedVersion,
        --   node.register 能看到第一个点, telemetry 能看到前几个 items。
        local seg = tostring(topic):match("([^/]+)$") or "?"
        local body = payload:match('"payload":(.*)$') or payload
        -- 时间窗也要打: node.register 的帧是【开机 0.7s】就冻住的, 那时候还没对时
        --   (NTP 2.3s)。时间窗离谱的话平台会直接 INVALID_MESSAGE —— 一帧死到底。
        local issued = tonumber(payload:match('"issuedAt":(%d+)'))
        local d = issued and (os.time() - issued) or nil
        log.info("vkboxlite", string.format("pub %s %dB t=%s %s", seg, #payload,
            d and (tostring(d) .. "s前") or "?", body:sub(1, 110)))
    end
    return ok
end

local function run_once(b)
    local sys = dep("sys", "sys")
    local t = topics(b)
    if not open_session(b) then return false end
    -- 等 CONNACK，20s
    local waited = 0
    while waited < 20000 do
        if S.connected then break end
        if not S.cli then return false end
        if sys then sys.wait(100) end
        waited = waited + 100
    end
    if not S.connected then
        S.last_err = S.last_err or "conack timeout"
        return false
    end

    -- 回连后先补 config.apply 的欠账，再报配置，然后进循环
    if S.pending_result then
        publish(S.cli, S.pending_result[1], S.pending_result[2])
        S.pending_result = nil
    end
    publish(S.cli, t.request, M.report_frame(b))
    S.need_report = false
    -- 2026-12-08: 连上顺手问一次"平台收到我的数据没有"(文档第 8 步, 可选)。
    --   应答里 lastTelemetryAt / nodes[].state 是现场最硬的证据; 帧 150B,
    --   每次连上发一次, 不影响池子。
    if not S.receipt_asked then
        S.receipt_asked = true
        publish(S.cli, t.request, vkboxlite.frame_receipt_query({
            bindingId = b.bindingId, credentialVersion = b.credVer or 1,
        }))
    end

    -- ⚠️ 2026-12-07(用户定的方向): 落盘后软重启一次 —— 但【回执必须先发出去】,
    --   它在 RAM 里(S.pending_result), 重启就没了。上面刚把它和 config.report
    --   publish 完, 这里留 2s 让 broker 把 QoS1 收下, 然后收尾回 _run 去重启。
    local ap = dep("apply", "svc/apply")
    if ap and ap.reboot_armed and ap.reboot_armed() then
        if sys then sys.wait(2000) end
        return true
    end

    while S.want and S.connected do
        local f = S.frame
        if f then
            S.frame = nil
            local is_apply = f.payload:find('"config.apply"', 1, true) ~= nil
            if is_apply then
                -- 落盘前先腾 20KB：MQTT client 是此刻最大的一块常驻
                destroy()
                collectgarbage("collect")
                S.apply_tried = true
            end
            local ot, op = M.on_frame(f.topic, f.payload, f)
            if ot and op then
                if is_apply then
                    S.pending_result = { ot, op }   -- 回连后补发
                    return true
                end
                publish(S.cli, ot, op)
            elseif is_apply then
                -- 帧没被受理（比如没绑定）：照样要回连
                return true
            end
        elseif S.need_report and S.cli then
            publish(S.cli, t.request, M.report_frame(b))
            S.need_report = false
        else
            -- 空闲: 池子里要有一块【干净的】大空间给平台随时推来的 config.apply
            --   (见上面"预留块"那段)。第一轮放掉开机占的那块, 之后每分钟
            --   刷新一次(池子被运行时吃掉的话换一块干净的出来)。
            reserve_refresh()
        end
        if sys then sys.wait(100) end
    end
    return true
end

function M._run()
    local sys = dep("sys", "sys")
    while S.want do
        local b = M.load_binding()
        if not b or not b.bindingId then
            if sys then sys.wait(5000) end
        else
            local ok = run_once(b)
            destroy()
            -- 落过盘(成或败)之后把这趟的零碎还回去。实测一次失败的
            --   config.apply 会把池子吃掉 ~48KB 不放(解析表 + 分片串 +
            --   cfg 的解码缓存), 下一帧 11KB 就再也进不来(2026-12-07
            --   14:09:34 `alloc 1184` 失败就是这一下)。成功那趟也顺手
            --   收一遍 —— 落盘后 poll 自己那份表本来就不靠缓存。
            if S.apply_tried then
                S.apply_tried = false
                local okc, cfgstore = pcall(require, "cfg")
                if okc and cfgstore and cfgstore.drop_cache then pcall(cfgstore.drop_cache) end
                collectgarbage("collect")
                log.info("vkboxlite", "apply 后回收: lua="
                    .. tostring(math.floor(collectgarbage("count"))) .. "K")
            end
            if not S.want then break end
            -- ⚠️ 2026-12-07(用户定的方向): 保存后软重启 —— 但【回执必须先发出去】。
            --   落盘那一轮 run_once 是带着 S.pending_result 返回的(回执还在
            --   RAM 里), 下一轮重连才会把它 publish 出去。所以这里必须看
            --   pending_result: 还有欠账就【不重启】, 等下一轮发完再重启。
            --   (v18 真机 18:18:05 踩过: 落盘后 79ms 就重启了, 回执丢了。)
            local ap = dep("apply", "svc/apply")
            if ap and ap.reboot_armed and ap.reboot_armed() and not S.pending_result then
                ap.reboot_now("平台 config.apply 落盘后")
            end
            if ok then
                S.backoff = 1
                if sys then sys.wait(1000) end
            else
                S.tries = S.tries + 1
                local w = S.backoff
                S.backoff = math.min(S.backoff * 2, 300)
                log.warn("vkboxlite", "reconnect in", w, "s:", tostring(S.last_err))
                if sys then sys.wait(w * 1000) end
            end
        end
    end
    S.task = nil
end

function M.start()
    if S.want then return true end
    local sys = dep("sys", "sys")
    if not sys or type(sys.taskInit) ~= "function" then
        return false, "sys 库不可用"
    end
    -- 连平台之前把预留块占上(池子这会儿还干净); open_session 建链时会放掉,
    -- 让下行 11KB 报文和第一拍注册都有确定的大块可用
    reserve_boot_take()
    S.want = true
    S.backoff = 1
    S.task = sys.taskInit(M._run)
    return true
end

function M.stop()
    S.want = false
    destroy()
end

function M.is_running() return S.want end
function M.is_connected() return S.connected == true end

-- 本地配置变了：下一轮发 config.report（+ 可选 node.register 由调用方自己发）
function M.request_report() S.need_report = true end

function M.kick()
    S.backoff = 1
    destroy()
    local sys = dep("sys", "sys")
    if sys and sys.publish then pcall(sys.publish, "vkboxlite_rx") end
end

-- ============================================================
-- 4. 上行
-- ============================================================

function M.publish_raw(topic, payload)
    if not S.cli or not S.connected then return false, "not connected" end
    return publish(S.cli, topic, payload)
end

-- ============================================================
-- 自检: 造一份 config.apply 发给【自己的】command topic
-- ============================================================
-- 为什么需要: 平台那头还没给这台设备配点表/触发下发时, 设备侧的
--   "收到 config.apply -> 落盘 -> 回执" 这条链没法验。
-- 而 broker 会把消息送回本机(本机订着 .../command), 于是这一发
--   走的是跟平台下发【完全一样】的路径: 解析 -> 落盘 -> 起轮询 -> 回执。
-- 顺带把 60 点落盘那个内存峰值也一起量了(真机上这是最危险的一步)。
--
-- ⚠️ PC 侧代替不了这件事: 新凭证的 ACL 认死 clientId, 别的 clientId
--   连上去直接 CONNACK rc=5; 用设备的 clientId 去发, 消息要么被
--   broker 当场投给 PC(设备拿不到), 要么因为没有订阅者被丢掉
--   (MQTT 3.1.1: 会话在线且无匹配订阅 -> 消息直接丢, 不排队)。
-- 造一份 n 点的 config.apply(纯函数, 不碰网络 —— 单测直接拿它去 parse)
function M.build_self_test(b, n)
    n = tonumber(n) or 60
    if n < 1 or n > 128 then return nil, "bad count" end
    local slave = tonumber(b.slave) or 1
    local nodeSn = tostring(b.nodeSn or (b.nodeKey or "node"))
    -- ⚠️ 2026-12-04: 整包【一次】拼出来(parts 表 + 一次 table.concat)。
    --   原来是这样: 先拼 60 个 property → table.concat 成 10.3KB → 再套信封
    --   format 成整包 —— 两次大分配, 而且两份同时在堆上, 峰值要 ~32KB 连续。
    --   真机实测(2026-12-04): 池里最大连续块只有 16~20KB, 于是
    --   "alloc 10308" 失败 —— 而且这个失败是【自检特有的】: 平台下发的报文
    --   是一次到位的(11KB 一块), 不需要 32KB 连续。自检比真实链路苛刻,
    --   测出来的失败会误导人。改成一次拼包后峰值只要 ~10.4KB 连续,
    --   和真实链路同量级 ✔
    local ts = now()
    local parts = {}
    local function put(s) parts[#parts + 1] = s end
    put(string.format(
        '{"protocolVersion":1,"requestId":"rq-selftest-%d","bindingId":"%s","credentialVersion":%d,'
        .. '"operation":"config.apply","issuedAt":%d,"expiresAt":%d,"payload":{'
        .. '"targetVersion":1,"baseRevision":0,"scope":["node:%s"],"takeover":true,'
        .. '"configSnapshot":{"targeted":true,'
        .. '"tsl":{"name":"ts_point","properties":[',
        ts, b.bindingId, b.credVer or 1, ts, ts + 300, nodeSn))
    -- n 条 property: A1..A60, 地址 0..59, uint16(跟平台下发那份真报文同形)
    for i = 1, n do
        if i > 1 then put(",") end
        put(string.format(
            '{"id":"A%d","name":"A%d","dataType":"integer","isReadonly":true,"unit":"","decimals":0,'
            .. '"modbus":{"slave":%d,"address":%d,"quantity":1,"functionCode":3,"dataType":"ushort"}}',
            i, i, slave, i - 1))
    end
    put(string.format(
        ']},'
        .. '"commInterfaces":[{"name":"rtu__dev_ttyS1","type":"mbRTUClient","enable":true,'
        .. '"param":{"name":"/dev/ttyS1","portName":"/dev/ttyS1","baudRate":9600,"dataBits":8,'
        .. '"stopBits":1,"parity":"N"}}],'
        .. '"devices":[{"name":"%s","protocol":"modbus","comm":"rtu__dev_ttyS1","addr":"%d",'
        .. '"tslName":"ts_point_%s"}]}}}',
        nodeSn, slave, nodeSn))
    return table.concat(parts)
end

-- 自检: 造一份 config.apply, 走【本机解析 + 落盘 + 回执】那条路
--
-- 为什么不能靠 broker 绕一圈(发到自己的 .../command, 等 broker 送回来):
--   新凭证的 ACL 只放行【平台 -> 设备】那个方向, 设备往 .../command 发会被
--   broker 直接拒(实测: 发完连接就被顶掉, rx 一直是 0)。
--   所以这里【直接调 on_frame】: 解析 -> 落盘 -> 起轮询 -> 回执这段
--   一个字不少, 只是省掉了 broker 这一段(那段是 broker 的活, 不是设备的)。
--
-- ⚠️ 顺带把 60 点落盘那个内存峰值也量了(真机上最危险的一步)。
--
-- 与真链路对齐: run_once 收到 config.apply 时先 destroy(client) + 回收, 再
-- on_frame(见 run_once 的 is_apply 分支)。这里照做 —— 否则自检会比真路径
-- 少 ~15KB 余量, 测出来的结论偏悲观。
-- 报文在拆 client 之前就拼好: 真路径里报文到达时 client 还活着, 11KB 必须
-- 当场放下, 这一步不能省。
function M.self_test(n)
    local b = M.load_binding()
    if not b or not b.bindingId then return false, "unbound" end
    local t = topics(b)
    -- 先回收一轮: 自检要尽量给"真落盘"一个干净的起点(前端轮询留下的
    -- 垃圾先清掉), 这样测出来的是链路本身要多少, 而不是被观测工具拖累
    collectgarbage("collect")
    local mi = (dep("rtos", "rtos") or {})
    local used0 = 0
    if type(mi.meminfo) == "function" then
        local okm, _, u = pcall(mi.meminfo, "lua")
        if okm and type(u) == "number" then used0 = u end
    end
    local body, err = M.build_self_test(b, n)
    if not body then return false, tostring(err) end
    if S.cli then
        destroy()
        collectgarbage("collect")
    end
    -- on_frame 返回 (result_topic, result_payload, action)
    local ot, op, action = M.on_frame(t.cmd, body)
    -- 自检的回执不发给平台: requestId 是造的, 发出去只会让平台侧的
    -- config-sync 记一笔对不上的回执。落盘结果靠重连后的 config.report 体现
    if action ~= "apply" and action ~= "dup" then
        return false, "on_frame 没受理: " .. tostring(action)
    end
    local used1 = 0
    if type(mi.meminfo) == "function" then
        local okm, _, u = pcall(mi.meminfo, "lua")
        if okm and type(u) == "number" then used1 = u end
    end
    -- ⚠️ 2026-12-07: 自检也走了真落盘那条路, 会把"保存后软重启"置位 ——
    --   但自检是诊断命令(verify60 / 现场量内存), 后面还要接着读 R:STAT,
    --   不能把它重启掉。这里显式清掉。
    local ap = dep("apply", "svc/apply")
    if ap and ap.clear_reboot then pcall(ap.clear_reboot) end
    return true, string.format("%s points, %dB, action=%s, luaUsed=%d->%d",
        tostring(tonumber(n) or 60), #body, tostring(action), used0, used1)
end

function M.publish_telemetry(items, nodeKey)
    local b = M.load_binding()
    if not b or not b.bindingId then return false, "unbound" end
    local t = topics(b)
    local json = vkboxlite.telemetry({
        bindingId = b.bindingId, now = now(),
    }, nodeKey or b.nodeKey, items)
    return M.publish_raw(t.tele, json)
end

-- node.register 的报文【造一次、缓存起来】。
-- ⚠️ 2026-12-07: 原来每次发布都现造:
--     payload_node_register(rows) -> 8KB 串, 再 envelope(...) 包一层 -> 又 8KB
--   一份 60 点的注册报文要 28KB 左右的零散分配(rows 表 + 两个串)。
--   启动瞬间第一次 tick 正好撞上分配不够(真机: alloc 8101 失败), 而原来
--   【每次重试都重新造一遍】—— 于是每失败一次就把池子啃掉一块, 越试越糟
--   (最大连续块 24576 -> 16384 -> 14336 -> 12288 一路往下掉)。
--   现在: 开机的池子最干净(空闲一百多 KB), 那时造一次缓存好; 之后重试只
--   重发缓存里的那一份, 不再有任何大块分配。
local REG = { rev = nil, envelope = nil }

-- 造好并缓存(不发布)。开机/配置变了之后调。
-- ⚠️ 2026-12-07: 用 frame_node_register 一次拼包(峰值只有最终那一份 8KB),
--   不再 payload 8KB + 信封 8KB 两连发。
function M.prepare_node_register(rows, revision)
    local b = M.load_binding()
    if not b or not b.bindingId then return false, "unbound" end
    REG.rev = revision or b.revision or ""
    local t = now()
    REG.envelope = vkboxlite.frame_node_register("node.register", {
        bindingId = b.bindingId, credentialVersion = b.credVer or 1, now = t,
    }, {
        nodeKey = b.nodeKey,
        deviceName = b.nodeSn or b.nodeKey,
        commName = "rtu1",
        slaveAddr = tonumber(b.slave) or 1,
        rows = rows,
        revision = REG.rev,
    })
    REG.issued = t
    REG.rows_n = #rows
    return true
end

-- 报文准备好了没有、里面有几个点。
-- ⚠️ 2026-12-07: 判据必须放在本模块(REG)里, 不能让调用方用 iot 的 S 表记 ——
--   iot.start() 里 reset_state() 会清空 S(v11 真机: 报文 0.66s 就备好了,
--   0.77s 被清掉, 于是 tick 以为没备好, 每 30 秒重造一次、次次失败,
--   报文一次都没发出去)。
function M.node_register_ready() return REG.envelope ~= nil end
function M.node_register_rows() return REG.rows_n or 0 end

-- 把缓存的注册报文作废 —— 采集面变了就得重造。
-- ⚠️ 2026-12-07 真机: 平台 config.apply 落盘成功之后, 设备还在重发开机
--   缓存的那份注册报文(rows=0), 平台看到的永远是"这台设备一个点都没有"。
--   调用方(iot)同时要把自己的 S.registered 清掉, 下一拍才会重造+重发。
function M.invalidate_node_register()
    REG.envelope, REG.rows_n, REG.rev, REG.issued = nil, 0, nil, nil
end

-- 发布(用缓存好的那一份; 没缓存就现造 —— 兜底)
-- ⚠️ 2026-12-07: 没缓存且没给 rows 时【直接失败】。原来会拿 rows=nil 现造,
--   结果给平台发了一份 rows=0 的空清单(v10 真机就是这么发的), 平台接管
--   takenOver=0 永远不下发, 而且这份空报文还会被当成缓存留着。
function M.publish_node_register(rows, revision)
    local b = M.load_binding()
    if not b or not b.bindingId then return false, "unbound" end
    if not REG.envelope then
        if not rows or #rows == 0 then return false, "还没有备好的注册报文" end
        local ok, err = M.prepare_node_register(rows, revision)
        if not ok then return false, err end
    end
    -- ⚠️ 2026-12-08 真机(硬证据): 这份报文是【开机 0.73s】冻的, 那时 RTC 还在
    --   2000-01-01(NTP 2.3s 才对时), 信封里 issuedAt/expiresAt 差了 27 年
    --   (日志: pub request 8301B t=850015944s前) —— 平台直接判 INVALID_MESSAGE,
    --   一帧死到底; 而且"重试只重发缓存"会让它一直死到重启。所以发之前查时间窗:
    --   ① 时钟还没对(2000 年)不许发 ② 报文签得超过 240s(expiresAt 就是 +300s)不许发。
    --   这种时候若给了 rows 就现造一份(那时钟已经对了), 没给就报 stale 让调用方补 rows。
    local t = now()
    if not REG.issued or t < CLOCK_MIN or REG.issued < CLOCK_MIN
        or math.abs(t - REG.issued) > 240 then
        if not rows or #rows == 0 then return false, "stale" end
        local okp, errp = M.prepare_node_register(rows, revision)
        if not okp then return false, errp end
        if (now() or 0) < CLOCK_MIN then return false, "stale" end
    end
    local topic = vkboxlite.topic(b.bindingId, b.credVer or 1, "request")
    return M.publish_raw(topic, REG.envelope)
end

return M
