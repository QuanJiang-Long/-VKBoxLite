--[[
iot/manual.lua -- manual lane: the device talks to the USER's own MQTT broker.

Why a separate file (2026-12-03, real device Air780EP):
  The manual lane (U4 data / U2 meta / U3 resources / MQTT connect+subscribe /
  hello) has NOTHING to do with the platform lane, but the code sat in iot.lua
  together with it -- so the platform lane had to carry the manual lane's
  bytecode in its resident heap.
  Measured on the device:
    platform lane resident : lua 296280/307192, biggest contiguous block 3KB
    -> mqtt.create() asks for ~15KB in one piece -> "E/mem memory allocation
       failed" -> Lua VM exit -> the device REBOOTS as soon as you switch to
       platform. The manual lane worked at the same memory level.
  Now the platform lane does not pay for the manual code, the tail of the pool
  grows, and mqtt.create() finds a block big enough.

  This module is loaded LAZILY: only when the device really enters the manual
  lane (or uses a manual-only command such as R:INFER / W:CFG).
]]

local util = require "util"
local cfg = require "core/config"
local log = util.log()

local sys = util.try("sys")
local json = util.try("json")
local mqtt = util.try("mqtt")
local rtos = util.try("rtos")
local mobile = util.try("mobile")
local socket = util.try("socket")
-- 兼容老固件: lbsLoc2.lua 加载时会自动启动 sys.taskInit, 直接用全局 _G.sys。
-- base 24.10 bsp V2002 上 _G.sys 未自动注入 -> sys=nil 崩
-- (lbsLoc2.lua:148 'attempt to index a nil value (field "sys")')。
-- 强制把 sys / socket / mobile 注册到 _G, 让 lbsLoc2 自带的协程能跑。
for _, lib in ipairs({ "sys", "socket", "mobile", "json", "bit", "zbuff", "pack" }) do
    local m = util.try(lib)
    if m and _G[lib] == nil then _G[lib] = m end
end
local MqttUtil = require "util/mqtt_util"
local collector = require "data/collector"
local cfgstore = require "cfg"
local mqttcfg = require "iot/mqttcfg"
local pubsched = require "iot/pubsched"
-- lbsLoc2 = 合宙免费 LBS 基站定位, 默认扩展库, 单基站 1.5km 精度,
-- 频率被卡死(官方口径 4h-2min), 工程上 30min 一次足够。
-- 取不到就 nil, 整段 LBS 流程直接跳过(prod 快照里它是占位空壳)。
local lbsLoc2 = util.try("lbsLoc2")
if lbsLoc2 then
    log.info("iot", "lbs lib: loaded, version=", lbsLoc2.version and lbsLoc2.version() or "?")
else
    local ok, err = pcall(require, "lbsLoc2")
    log.info("iot", "lbs lib: MISSING, require:", ok, err)
end

-- Shared with iot.lua (this module's host): S is the SAME state table, so a
-- write on either side is visible on both.
local shared = require("iot/iot")._shared
local S = shared.S
local monmod = shared.monmod
local mon_status = shared.mon_status
local get_mode = shared.get_mode
local lane = shared.lane
local poll_slot = shared.poll_slot
local active_cfg = shared.active_cfg
local reclaim_if_high = shared.reclaim_if_high
local device_id = shared.device_id
local default_client_id = shared.default_client_id
local alias_map = shared.alias_map
local heap_info = shared.heap_info
local census = shared.census

-- ⚠️ 12-fix-7 (2026-10-28): U4 降级分包的每包点数。
--   整包(77 个点 ≈ 6KB)拼不出来时(碎片化), 按这个数拆成 ~2KB 的小包,
--   同一个 topic 分几条发。2KB 在碎片池里比 6KB 好找得多。
-- 2026-11-03: 16 点/包 (~1KB 连续块), 整包上限 64 点(超过直接拆)
local U4_CHUNK_PTS = 16
local U4_WHOLE_MAX = 64

-- 前向声明: 下面这两个函数在文件后面才定义, 但前面的代码会调它们。
--   不先声明成 local 的话, 调用点会解析到【全局】(nil) -> 运行时报
--   "attempt to call a nil value"。luac -l 能看出来(GETGLOBAL)。
local task_main
local kick

local M = {}

----------------------------------------------------------------------
-- region 407-632
-- ===== 收拢重复样板的 helper =====
-- 上行帧的 7 个发送点(send_meta/send_topo/send_gw_res/func_reply/reply_config/
-- send_hello/claim_ok 的 did 解析)原来各写一遍"判连接 + pcall + tostring(e)",
-- 抄 7 遍必然改一处漏一处。pub 同时是连接闸门: 未连接就返回 false, "未连接"
local function pub(topic, body, qos)
    if not S.client or not S.connected then return false, "未连接" end
    -- ⚠️ diag-1 (2026-10-30): 捕获 MQTT 原生返回值。
    --   原来 pcall 只判"有没有抛异常", 丢弃了 publish 的返回值 —— 但 MQTT
    --   库完全可能返回 false(broker 拒收/缓冲区满/QoS 降级)而不抛异常,
    --   此时 ok=true, 日志打 "topology posted" 实际是假成功。
    --   改成 pcall(func, ...) 形式同时也省掉每次创建一个闭包(12-fix 系列
    --   一直在压碎片, 闭包也是堆上的短命对象)。
    local ok, result = pcall(S.client.publish, S.client, topic, body, qos or 1)
    if not ok then return false, tostring(result) end
    if result == false then return false, "mqtt publish returned false" end
    return true
end

-- 当前网关 SN, 取不到返回 nil。7 个调用点都要它, 各自判空后报不同的错
local function cur_did()
    local d = S.device_id or device_id()
    return (d and d ~= "") and d or nil
end

-- U3/U7 共用的 [{id,value,ts}] 数组。ts 传 nil 则不带该字段(U7 不要 ts)
-- id 兜底 "unknown": downlink_write 已保证 rid 非空, 但这是平台核销指令的
-- 键, 缺了平台对不上是哪一条, 代价只是一行 or
local function items_json(list, ts)
    local out = {}
    for _, it in ipairs(list) do
        local v = MqttUtil.jnum(it.value) or "null"
        out[#out + 1] = ts
            and string.format('{"id":%s,"value":%s,"ts":%s}', MqttUtil.jstr(it.id or "unknown"), v, ts)
            or string.format('{"id":%s,"value":%s}', MqttUtil.jstr(it.id or "unknown"), v)
    end
    return "[" .. table.concat(out, ",") .. "]"
end

-- csq 为 0 即未注册。全项目只此一处定义 —— send_meta 的 netRegister 字段和
-- net_ready 的建连判据原本是两套同形算法, 口径一旦漂移, 平台看到的注册状态
-- 和设备实际能否建连就对不上, 且两边都不报错
local function net_registered(csq)
    return not (type(csq) == "number" and csq == 0)
end

-- ⚠️ 12-fix-7 (2026-10-28): 把一个从机的点表切成若干块(降级分包用)。
--   切法: 每块 chunk 个点, 块内保持原顺序(平台按 id 覆盖, 顺序不影响)。
--   ⚠️ 只在整包分配失败时用 —— 正常路径一个字节都不变。
local function split_points(pts, chunk)
    local out = {}
    local n = #pts
    if n == 0 then return out end
    chunk = chunk or U4_CHUNK_PTS
    if chunk < 1 then chunk = 1 end
    local i = 1
    while i <= n do
        local last = math.min(i + chunk - 1, n)
        local part = {}
        for j = i, last do part[#part + 1] = pts[j] end
        out[#out + 1] = part
        i = last + 1
    end
    return out
end
-- 单测钩子(tests/lua/test_u4_split.lua 用; 设备逻辑不依赖)
M._test_split_points = split_points

-- U4 按子设备逐条上报: /sys/thing/node/property/post/{gwSn}-{n}。
-- n = 子设备序号, 按从机地址升序排(同一份配置只有一个 slave, 所以轮询档
-- 恒为 1; sniff 档才可能有多个从机)。从机地址从 key 里取:
--   sniff 的 key 是 "reg{addr}"(见 bus/mon.lua push_rsp_value, 不带 s<slave>_ 前缀)
--   轮询的 key 是配置里的 name 或 "r{addr}"(见 bus/poll.lua), 不带从机号
--   —— 一份轮询配置只有一个 slave(cfg.normalize_poll), 直接取那份的
-- 少了 -{n} 这个后缀, 平台无法把数据归属到子设备, 上报等于白发
-- ⚠️ 2026-11-03: 预分配共享缓冲区（U4 分包用）
--   表分配可以省 ~2KB/轮（Lua 字符串不可变，字符串那部分省不掉）。
-- ⚠️ 2026-12: 这个块原来放在文件后面（build_items 之后），而 build_items
--   就要用 SHARED_BUF.u4_items —— Lua 的 local 从【声明那行往后】才可见,
--   声明在后面的写法在 build_items 里解析成【全局】SHARED_BUF(nil),
--   一进来就 "attempt to index a nil value (global 'SHARED_BUF')"。
--   publish() 有 pcall 兜着, 现场表现只是"U4 不发了"(日志里 build_items failed),
--   根本看不出是作用域问题 —— 靠 luac -l 看到 GETGLOBAL 才定位到。
--   现在块放在 build_items 之前。
local U4_BUF_SIZE = 64     -- U4 分包上限
local SLAVE_BUF_SIZE = 4   -- 最多 4 个从机

local SHARED_BUF = {
    -- 数据上报用
    u4_items = {},        -- 64 槽（U4 分包）
    u4_by_slave = {},     -- 4 槽（从机分组）
}

-- 初始化预分配槽位
for i = 1, U4_BUF_SIZE do
    SHARED_BUF.u4_items[i] = nil
end
for i = 1, SLAVE_BUF_SIZE do
    SHARED_BUF.u4_by_slave[i] = nil
end

local function build_items()
    -- 2026-11-03: 构建前强制 trim + 双次 GC，确保有足够连续块 (~1KB)
    --   方案 A(阈值 160KB)无效：bfail 仍在 215.6KB 触发，GC 无法整理碎片
    --   改为每次 U4 构建前都清理，虽然增加 CPU 开销但能显著减少 bfail
    pcall(collector.trim_cache)
    local mon = monmod(false)          -- sniff 没跑过就没有"最近请求"要清
    if mon then pcall(mon.trim_reqs) end
    collectgarbage("collect")
    collectgarbage("collect")
    -- ⚠️ 12-fix-3: 先取一次配置, 下面 alias_map(c) 复用它, 别再各自去
    --   active_cfg() —— 那等于把整份配置反序列化两遍。
    local c = active_cfg()
    local amap = alias_map(c)
    local cfg_slave = c and c.slave or nil
    -- 过滤: 只发当前 mode 应该有的 alias, 避免切档残留数据被当成当前数据误发
    -- 例: sniff 累积的 reg<addr> 不该在 pollpull 模式上报
    --
    -- sniff 模式特殊: 旁听推断的 alias 跟 cfg.regs 不对应, 全发 (sniff 自己
    -- 在推断寄存器表, alias 是 reg<addr> 格式, 不在 cfg.regs.name 里)
    --
    -- pollpull/poll/manual 模式: 只发 cfg.regs.name 里的 alias (cfg.regs 是真表)
    -- 平台刚下发时 cfg.regs 是空, build_items 返回空, 不发
    local sniff_mode = get_mode() == "sniff"
    local allowed
    if not sniff_mode and c and c.regs then
        allowed = {}
        for _, r in ipairs(c.regs) do allowed[r.name] = true end
    end
    local by_slave, order = {}, {}
    -- sniff 别名表: 用户在推断表里给 reg<addr> 起的名字, 优先于一切
    local smap = cfgstore.alias_map()
    -- ⚠️ topo-ack-filter (2026-10-30): 拓扑未成功上报前, 不发 U4 数据。
    --   S.topo_ack_props 为 nil 表示还没成功发过拓扑, 平台侧没有物模型,
    --   发数据过去平台也认不出。等拓扑成功上报后, S.topo_ack_props 才会被设置。
    --   2026-11-03: 仅 sniff 模式受此闸门控制。platform 模式从平台拉配置,
    --   平台已知属性, 不需要等拓扑上报。
    local ack = sniff_mode and S.topo_ack_props or nil
    if sniff_mode and not ack then
        -- sniff 模式: 拓扑还没成功上报过, 不发 U4 (返回空 items)
        return {}
    end
    for k, d in pairs(collector.get_all_latest()) do
        local vs = MqttUtil.jnum(d.value)
        if vs then
            -- V1-4 合宙: sniff 用 mon.infer 的 slave, 其他用 cfg_slave
            -- 原代码 reg<addr> 格式硬编码 slave=1, 多从机场景会错位
            local slave
            if sniff_mode then
                local infer_data = mon and mon.infer and mon.infer()
                slave = (infer_data and infer_data.slave) or 1
            else
                slave = cfg_slave
            end
            if slave and (sniff_mode or allowed == nil or allowed[k]) then
                -- id: 别名表配了用别名, 否则用键本身; name: 名字 > 别名 id > cfg alias > 键
                local sa = smap[k]
                local pid = (sa and sa.id ~= "" and sa.id) or k
                -- ⚠️ topo-ack-filter: 只发拓扑里已成功上报的属性。
                --   新发现的属性(不在 ack 里)暂时不发, 等拓扑更新后再发。
                --   避免平台收到物模型里没有的属性数据, 导致数据被丢弃或报错。
                --   2026-11-03: 仅 sniff 模式受此过滤, platform/manual 的 ack=nil 直接放行
                if not ack or ack[pid] then
                    if not by_slave[slave] then
                        by_slave[slave] = {}
                        order[#order + 1] = slave
                    end
                    local pname = (sa and sa.name ~= "" and sa.name)
                        or (sa and sa.id ~= "" and sa.id)
                        or amap[k] or k
                    by_slave[slave][#by_slave[slave] + 1] =
                        string.format('{"id":%s,"name":%s,"value":%s,"ts":%s}',
                            MqttUtil.jstr(pid), MqttUtil.jstr(pname), vs, MqttUtil.ms_of(d.ts))
                end
            end
        end
    end
    table.sort(order)
    -- ⚠️ 2026-11-03: 使用预分配缓冲区，避免每次创建新表
    local items = SHARED_BUF.u4_items
    for i = 1, #items do items[i] = nil end
    for n, slave in ipairs(order) do
        local pts = by_slave[slave]
        -- 2026-11-03: 超过 64 个点直接拆分(不试整包), 避免大包分配失败
        if #pts > U4_WHOLE_MAX then
            local chunks = 0
            for _, part in ipairs(split_points(pts, U4_CHUNK_PTS)) do
                local cok, cbody = pcall(function()
                    return "[" .. table.concat(part, ",") .. "]"
                end)
                if cok then
                    items[#items + 1] = { idx = n, slave = slave, body = cbody }
                    chunks = chunks + 1
                end
            end
            log.info("iot", "u4 split " .. #pts .. " points into " .. chunks .. " chunks (>64)")
        else
            -- ⚠️ 12-fix-7 (2026-10-28): 整包拼不出来时【降级分包】。
            --   现场(41 分钟): lua=222KB/300KB, table.concat 一次要 ~6KB 连续块
            --   -> "not enough memory for buffer allocation" -> U4 停发;
            --   同期拓扑那条只要 1.2KB 也失败 —— 说明不是"包太大", 是池子碎了。
            --   先试整包(正常路径一个字节不变, 平台行为不变), 失败才按块拆,
            --   同一个 topic 分几条发。总发不出去和只发一半, 当然是后者好。
            local ok, body = pcall(function()
                return "[" .. table.concat(pts, ",") .. "]"
            end)
            if ok then
                items[#items + 1] = { idx = n, slave = slave, body = body }
            else
                local chunks = 0
                for _, part in ipairs(split_points(pts, U4_CHUNK_PTS)) do
                    local cok, cbody = pcall(function()
                        return "[" .. table.concat(part, ",") .. "]"
                    end)
                    if cok then
                        items[#items + 1] = { idx = n, slave = slave, body = cbody }
                        chunks = chunks + 1
                    end
                end
                S.build_fail = (S.build_fail or 0) + 1
                log.warn("iot", "u4 body alloc failed, split " .. #pts .. " points into "
                    .. chunks .. " chunks")
            end
        end
    end
    return items
end
----------------------------------------------------------------------
-- region 757-850
-- 识别闸门 (2026-10): sniff 档识别未成功(识别中/无结果/兜底失败)时不上报。
-- 详见 lua/README.md「识别未成功前不上报」
local function pub_blocked()
    if get_mode() ~= "sniff" then return false end
    local st = mon_status()
    if st.detecting then return true end
    local d = st.detected
    if not d or d.baud == nil then return true end
    if d.fallback then return true end
    return false
end

-- U4 子设备数据上报。topic = profile 出的 base, 是否加 -{n} 后缀看档位:
--   自动档 = PLATFORM_PUB_TOPIC 固定常量, 按 V3 契约拼 -{n}
--   手动档 = 用户填的 pub_topic, 原样用不加后缀
-- -{n} 是平台认子设备用的: 少了平台认不出数据归属哪个子设备, 上报等于白发。
-- 但手动档连的是用户自己的 broker、用用户自己的命名, 用户也按原样订阅 ——
-- 加个 -1 之后平台那头什么都收不到(实测踩过), 所以手动档不加
local function publish()
    if not S.client or not S.connected then return false end
    -- 识别未成功前不上报 (见 pub_blocked)
    if pub_blocked() then return false end
    -- idle 模式短路: collector.dataCache 可能残留之前切档前的数据, idle 不该发
    -- (跟 should_pub_platform 一样, idle 不上送任何平台数据, 包括 U4)
    if get_mode() == "idle" then return false end
    -- pcall: build_items 里拼上报 body 也是大字符串, 一次分配失败不该掀掉
    -- 整个 task (2026-10, 与 topo_sig 同一个道理)
    -- ⚠️ 12-fix-7: 拼之前先按水位回收一次 —— 现场 41 分钟时 77 个点的
    --   ~6KB 整包申请不到, U4 直接停发(日志里 pub=60/0 看不出来)。
    reclaim_if_high()
    local ok, items = pcall(build_items)
    if not ok then
        S.build_fail = (S.build_fail or 0) + 1
        log.warn("iot", "build_items failed, skip publish: " .. tostring(items))
        return false
    end
    if #items == 0 then return false end
    local base = S.pub or ""
    if base == "" then return false end
    -- ⚠️ 12-fix-4: mqttcfg.load() 原来在下面那个循环里(每从机一次),
    --   而它每次都要 fskv.get + json.decode 整份 MQTT 配置。提到循环外。
    local mc = mqttcfg.load()
    local manual = mc.manual_on
    local qos = mc.qos
    local any = false
    for _, it in ipairs(items) do
        local topic = manual and base or (base .. "-" .. it.idx)
        -- ⚠️ diag-1 (2026-10-30): 同 pub() —— 捕获 MQTT 原生返回值, 不再丢弃。
        --   result==false 说明 MQTT 库内部拒绝了这个包(缓冲区满/broker 限流),
        --   跟 pcall 失败(抛异常)一样计入 failed, 日志里写清原因。
        local ok, result = pcall(S.client.publish, S.client, topic, it.body, qos)
        if ok and result ~= false then
            S.published = S.published + 1
            any = true
        else
            S.failed = S.failed + 1
            local reason = ok and "mqtt publish returned false" or tostring(result)
            log.warn("iot", string.format("publish fail sub %d (slave %d): %s",
                it.idx, it.slave, reason))
        end
        -- 2026-11-03: 每发完一包主动 GC，回收临时 JSON 字符串 (~1KB)
        --   单从机分包后 3-6 个包连续发送，每包 ~1KB 临时字符串，
        --   不立即回收会累积到下次 GC 周期 (15 秒)，加剧碎片化
        collectgarbage("collect")
    end
    if any then
        -- 12-fix-4: 脏标记交给 pubsched 统一管(这里只留个镜像给 R:STAT 看)
        pubsched.sent("prop")
        S.dirty = false
        S.last_pub = os.time()
    end
    return any
end

-- ===== 结构普查 (12-fix-4, 2026-10-28) =====
--
-- 为什么要有: 2026-10-28 现场崩了两次, 光看 mem 水位看不出"是哪个结构在涨"
-- (used 一直在 260~277KB 之间晃, 活对象和垃圾混在一起分不清)。
-- 这一行把关键结构的条目数 + 堆水位一次列出来, 现场一崩, 最后那行
-- census 就直接指出是谁在长。
--
-- 成本: 一次 string.format + 一次 collectgarbage("count"), 30 秒一次。
--   ⚠️ 绝不能用 collectgarbage("collect") —— 那是完整回收, 有毫秒级暂停,
--      放热路径上有让 UART 环形缓冲溢出的风险。这里只【读】count。
--
-- ⚠️ 12-fix-5 (2026-10-28): 单位写错了, 这一行一直是瞎的!
--   原来打的是 collectgarbage("count") / 1024, 可 LuatOS 这个接口【返回的
--   就是 KB】(不是标准 Lua 的字节) —— 于是每一行都打成 "lua=0.2KB",
--   现场看着像"堆才用了 0.2KB", 白白误导了两轮排查。设备上
--   R:STAT 的 lua_kb 字段(直接取 count)显示的是 190~231, 才是真水位。
--   现在 census 和 R:STAT 用同一个口径, 两边数字能对得上。
--
-- 追加的两个字段(fps / push)是为了直接看出【垃圾产生速率】:
--   现场 48 帧/秒 × 每帧 ~1.2KB 垃圾 ≈ 58KB/秒, 300KB 的堆几分钟就碎。
----------------------------------------------------------------------
-- region 960-1184
-- ⚠️ 2026-12: 老平台的拓扑拼串(serial_json)删了 —— 只被 build_topo 用,
--   那段整个退役。新协议的 node.register 里串口参数由
--   vkboxlite.payload_node_register 自己带。

local function fw_num()
    local v = _G.VERSION or ""
    local a, b, c = v:match("^(%d+)%.(%d+)%.(%d+)")
    if not a then return 0 end
    return tonumber(a) * 10000 + tonumber(b) * 100 + tonumber(c)
end

-- 不带 nodes 的那帧: 网关元数据。字段名/类型照平台 V3 文档示例, 一个不多一个
-- 不少 —— 少字段平台解析不出, 多字段可能按未知字段整包拒收。
-- 无源的字段(imei/iccid/longitude/latitude)按注释留空或整项不发, 不编假值
-- 19-fix: deviceName 字段按 mode 分流:
--   manual/platform 模式: 留空字符串 (用户决策 2026-10-16)
--   sniff 模式: 不动, 仍用 "VKBOXLite-" .. did
local function send_meta()
    local did = cur_did()
    if not did then return false, "无 SN" end
    -- 识别未成功前不上报 (见 pub_blocked)
    if pub_blocked() then return false, "识别未完成" end
    local csq = MqttUtil.mcall(mobile, "csq")
    if type(csq) ~= "number" then csq = nil end
    local p = {}
    -- V3 平台要求顶层 vendor/model/fwVersion (元数据帧和拓扑帧都要带)
    -- 记录 1: send_meta 删 vendor/model/fwVersion (用户决策, send_topo 跟 send_hello 保留)
    p[#p + 1] = string.format('"sn":%s', MqttUtil.jstr(did))
    p[#p + 1] = string.format('"deviceSn":%s', MqttUtil.jstr(did))
    p[#p + 1] = string.format('"imei":%s', MqttUtil.jstr(MqttUtil.imei(mobile)))
    p[#p + 1] = string.format('"iccid":%s', MqttUtil.jstr(tostring(MqttUtil.mcall(mobile, "iccid") or "")))
    p[#p + 1] = string.format('"fw":%s', MqttUtil.jstr("v" .. (_G.VERSION or "0.0.0")))
    p[#p + 1] = string.format('"firmwareVersion":%d', fw_num())
    p[#p + 1] = string.format('"hw":%s', MqttUtil.jstr(cfg.PLATFORM_MODEL))
    p[#p + 1] = string.format('"capabilities":[%s]', '"modbus","mqtt"')
    -- 19-fix: deviceName 按 mode 分流
    local mode = get_mode()
    if mode == "manual" or mode == "platform" then
        p[#p + 1] = string.format('"deviceName":%s', MqttUtil.jstr(""))
    else
        p[#p + 1] = string.format('"deviceName":%s', MqttUtil.jstr("VKBOXLite-" .. did))
    end
    p[#p + 1] = string.format('"serialNumber":%s', MqttUtil.jstr(did))
    if csq then p[#p + 1] = string.format('"csq":%d', csq) end
    p[#p + 1] = string.format('"netRegister":%s', tostring(net_registered(csq)))
    p[#p + 1] = string.format('"networkAddress":%s', MqttUtil.jstr(mqttcfg.load().host))
    p[#p + 1] = string.format('"isShadow":0')
    p[#p + 1] = string.format('"summary":%s', MqttUtil.jstr("VKBoxLite Bootstrap"))
    -- deviceType 固定 3 (产品定义: 网关). locationWay 0=未定位/2=LBS 成功
    p[#p + 1] = '"deviceType":3'
    p[#p + 1] = '"locationWay":' .. (S.lbs and "2" or "0")
    -- LBS 取到时加经纬度 (成功改 2 + 加两字段); 取不到按 send_meta 上方
    -- "无源不发"规矩整项不写, 不编 0/0 假装定位
    if S.lbs then
        p[#p + 1] = string.format('"latitude":%.6f', S.lbs.lat)
        p[#p + 1] = string.format('"longitude":%.6f', S.lbs.lng)
    end
    -- V3 平台 ts 毫秒 (13 位)
    -- ⚠️ 12-fix-11 (2026-10-29): ts 改用 MqttUtil.ms_of(os.time())。
    --   原来写的是 os.time()*1000 —— 32 位固件上这是【整数回绕】:
    --   实测 os.time()*1000 = -2036609728(负数!), 因为 1.75e9 × 1000
    --   早就超出了 32 位整数的范围, Lua 5.3 的整数乘法直接绕回去。
    --   ms_of() 是框架里早就有的正确写法(秒 → 13 位毫秒串, 绕开 int32)。
    --   ⚠️ ts 的 JSON 类型从"数字"变成"字符串" —— U4 的 ts 本来就是字符串
    --   (平台在收 ✓), 这里跟 U4 保持一致。
    p[#p + 1] = string.format('"ts":%s', MqttUtil.ms_of(os.time()))
    return pub(string.format(cfg.PLATFORM_INFO_TOPIC, did), "{" .. table.concat(p, ",") .. "}", 1)
end

local function meta_sig()
    local lbs_lat = S.lbs and S.lbs.lat or 0
    local lbs_lng = S.lbs and S.lbs.lng or 0
    return string.format("%s|%s|%s|%.6f|%.6f", MqttUtil.imei(mobile),
        tostring(MqttUtil.mcall(mobile, "iccid") or ""),
        tostring(mqttcfg.load().host or ""), lbs_lat, lbs_lng)
end

-- LBS 单基站免费定位 (合宙 lbsLoc2 默认扩展库).
-- 失败返回 nil, 成功返回 {lat, lng}. lbsLoc2.request 返回 lat/lng 是 string
-- (整数 3 位 + 小数 7 位, 例 "031.1346219"), 这里 tonumber 转 number 便于
-- fingerprint 算等值比较
local function lbs_request()
    if not lbsLoc2 or not mobile then return nil end
    -- 必须先扫基站, 不扫 lbsLoc2 内部 getCellInfo 取不到就直接 return nil
    pcall(mobile.reqCellInfo, 15)
    if sys and type(sys.waitUntil) == "function" then
        sys.waitUntil("CELL_INFO_UPDATE", 3000)
    end
    local ok, r1, r2 = pcall(lbsLoc2.request, 5000)
    if not ok then log.warn("iot", "lbs request err:", r1); return nil end
    if r1 == nil or r2 == nil then return nil end
    local lat, lng = tonumber(r1), tonumber(r2)
    if type(lat) ~= "number" or type(lng) ~= "number" then return nil end
    log.info("iot", "lbs got:", lat, lng)
    return { lat = lat, lng = lng }
end

-- U3: 网关自身资源。口径要说清, 否则平台拿阈值做告警会定错:
--   ram_percent  = rtos.meminfo("sys") 已用/总量, 真实系统内存(比 Lua 堆全)
--   uptime_sec   = os.clock() 秒级单调计数, 开机起算, 不受 NTP 跳变影响
--   cpu_percent  = 本框架主循环的忙碌占比(真实测量, 不是 MCU 的 CPU 占用率)。
--                 LuatOS 没有 OS 级 CPU 接口(README 记过 fsinfo/fs 都不存在),
--                 与其编一个 0 骗平台, 不如报一个能测的量。平台若按 90% 做
--                 CPU 告警, 得知道这个口径 —— U5 告警本次不做(已确认)
-- U5 资源告警阈值表 (百分比)
local EVENT_THRESHOLD = { ram = 85, cpu = 90, disk = 90 }

-- LuatOS 平台文件系统用量。rtos.fsinfo(path) 返回 total,used。内核没
-- 暴露就返回 nil — 该资源不参与告警, 不影响其他两个。
local function disk_used_pct()
    if not rtos or type(rtos.fsinfo) ~= "function" then return nil end
    local ok, total, used = pcall(rtos.fsinfo, "/")
    if not ok or type(total) ~= "number" or total <= 0 then return nil end
    return math.floor(used * 1000 / total) / 10
end

-- U5: 资源告警。payload 严格按 V3 文档 (sn/type/subtype/level/value/threshold/ts)
local function send_event(subtype, value, threshold)
    local did = cur_did()
    if not did then return false end
    local body = string.format(
        '{"sn":%s,"type":"resource_alarm","subtype":%s,'
        .. '"level":"warn","value":%s,"threshold":%s,"ts":%d}',
        MqttUtil.jstr(did), MqttUtil.jstr(subtype),
        tostring(value), tostring(threshold), os.time())
    return pub(string.format(cfg.PLATFORM_EVENT_TOPIC, did), body, 1)
end

-- 上升沿触发: value>=threshold 时只在状态从 false→true 的瞬间上报,
-- 状态保持不刷; 回到 threshold 以下把状态清掉, 下次越界再上报。
-- 节流 30s 防止阈值附近抖动连续上报。
local function check_event_threshold(ram_pct, cpu_pct)
    S.event_state = S.event_state or { ram = false, cpu = false, disk = false }
    S.event_at = S.event_at or 0
    local now = os.time()
    if (now - S.event_at) < 30 then return end
    local disk = disk_used_pct()
    local resources = {
        ram  = { value = ram_pct, threshold = EVENT_THRESHOLD.ram },
        cpu  = { value = cpu_pct, threshold = EVENT_THRESHOLD.cpu },
    }
    if disk then
        resources.disk = { value = disk, threshold = EVENT_THRESHOLD.disk }
    end
    for sub, r in pairs(resources) do
        local crossed = r.value >= r.threshold
        if crossed and not S.event_state[sub] then
            send_event(sub, r.value, r.threshold)
            S.event_state[sub] = true
            S.event_at = now
        elseif not crossed and S.event_state[sub] then
            S.event_state[sub] = false
        end
    end
end

local function send_gw_res()
    local did = cur_did()
    if not did then return false end
    -- 识别未成功前不上报 (见 pub_blocked)。U5 资源告警的判定在函数末尾
    -- (check_event_threshold), 这里一并挡掉 —— 识别扫描吃 CPU, 忙碌占比
    -- 虚高容易撞 cpu>=90 阈值, 误发一条资源告警给平台
    if pub_blocked() then return false end
    local total, used = heap_info()
    local ts = MqttUtil.ms_of(os.time())
    local ram = 0
    if total and total > 0 then
        ram = math.floor(used * 1000 / total) / 10
    end
    local cpu = 0
    if S.busy_s and S.span_s and S.span_s > 0 then
        cpu = math.min(100, math.max(0, math.floor(S.busy_s * 1000 / S.span_s) / 10))
    end
    local ok = pub(string.format(cfg.PLATFORM_RES_TOPIC, did),
        items_json({
            { id = "ram_percent", value = ram },
            { id = "uptime_sec", value = math.floor(os.clock()) },
            { id = "cpu_percent", value = cpu },
            { id = "IMEI", value = MqttUtil.imei(mobile) },
            { id = "ICCID", value = tostring(MqttUtil.mcall(mobile, "iccid") or "") },
        }, ts), 1)
    -- V1-5 合宙: 无论成功失败都推进 res_at, 避免失败后死循环重试
    S.res_at = os.time()
    if not ok then return false end
    -- 占用比是"上一个区间"的值, 发完就归零重新攒。不清的话 busy 一直涨而
    -- span 涨得更快, 占比会越算越小, 平台看到的是个单调下降的假曲线
    S.busy_s, S.span_s = 0, 0
    -- U5 阈值检测: 上升沿触发, 防刷屏
    check_event_threshold(ram, cpu)
    return true
end

-- ⚠️ 2026-12: U7 指令回执(func_reply)删了 —— 它的唯一调用点是老平台的
--   handle_downlink(property/set 的回执), 那条路整个退役。新协议的指令回执
--   走 $vkbox/v1 的 .../result, 由 vkboxlite_link 发。
--
-- 订阅清单。
--
-- ⚠️ 2026-12: 老平台那 5 条 (/sys/thing/gw/config/get、gw/service/invoke、
--   node/service/invoke、gw/property/set、gw/property/get) 整块删掉了。
--   理由有两个:
--     ① 新协议只订 $vkbox/v1/b/{bindingId}/c/{ver}/command 一个 topic,
--        订阅由 iot/vkboxlite_link.lua 负责, 不走这里;
--     ② 新凭证的 ACL 只放行 $vkbox/v1/... —— 订老 topic 会被 broker 直接
--        断连(1005), 表现为"刚连上就掉线", 极难查。
--   手动档的唯一入口是用户自己填的 sub_topic, 这条一直都在。
local function build_subs()
    local subs = {}
    local function add(t)
        if not t or t == "" then return end
        for _, x in ipairs(subs) do
            if x == t then return end
        end
        subs[#subs + 1] = t
    end
    if get_mode() == "idle" then return subs end
    add(S.sub)
    return subs
end

local function should_pub_meta()
    local m = get_mode()
    if m == "idle" then return false end
    return true
end
----------------------------------------------------------------------
-- region 1186-1376
-- 销毁 client。on_mqtt 的 error 分支也要调, 所以必须定义在它之前
-- (local function 是词法作用域, 写在后面会让 on_mqtt 里那个名字解析到全局 nil)
local function destroy_client()
    if S.client then
        -- 先关自动重连再断开, 否则断开后库仍会自行重连, 留下僵尸 client 占十几 KB
        pcall(function() S.client:autoreconn(false) end)
        pcall(function() S.client:disconnect() end)
        pcall(function() S.client:close() end)
        S.client = nil
    end
    S.connected = false
    S.subscribed = false
    collectgarbage("collect")
end

local function on_mqtt(cli, event, data, payload)
    if event == "conack" then
        S.connected = true
        S.backoff = 1
        S.reject_reason = nil
        -- 12-fix-4: 新连接要重新报到 —— pubsched 的闸门状态也得重置,
        --   否则重连后第一次上报还要再等 30 秒(闸门是按上次发送时间算的)。
        pubsched.reset()
        -- 每个新连接都要重新报到。reset_state 只在 start() 时跑, 不断线重连
        -- 不会清 hello_at —— 不清的话重连后 task_main 的"连接后补发"分支
        -- (判 hello_at == 0)永远不成立, 平台那头看到的是设备中途消失再回来,
        -- 而没有任何 hello
        S.hello_at = 0
        -- meta_sig 同理: 重连后 task_main 的"指纹变了就发 send_meta"分支
        -- 不会重置 meta_sig, 指纹不变就不发, 平台 / 用户 broker 拿不到最新
        -- 元数据。清掉后下一轮 loop 必发第一帧 (跟 hello_at 同套路)
        S.meta_sig = nil
        local subs = build_subs()
        S.subs = subs
        S.subscribed = false
        -- qos 只取一次: mqttcfg.load 要读 fskv 解 JSON, 挂在循环里等于每个 topic 解一遍
        local qos = mqttcfg.load().qos
        for _, t in ipairs(subs) do
            local sok, serr = pcall(function() cli:subscribe(t, qos) end)
            -- 订阅成功才算已订阅, 否则 status 失真
            if not sok then log.warn("iot", "subscribe fail:", t, tostring(serr)) end
            S.subscribed = S.subscribed or sok
        end
        log.info("iot", string.format("conack ok, subscribed=%s, topics=[%s]",
            tostring(S.subscribed), table.concat(subs, " ")))
    elseif event == "recv" then
        -- ⚠️ 2026-12: 老平台的下行分发(handle_downlink)删了 —— 平台档走
        --   $vkbox/v1 的 vkboxlite_link 自己收自己分发; 手动档收的是用户自己
        --   broker 上的东西, 老协议那套(property/set 写寄存器等)不再需要。
        --   这里【不丢弃】: 记一笔, 便于现场看"到底有没有人在发"。
        S.rx_frames = (S.rx_frames or 0) + 1
        S.rx_last_topic = tostring(data)
    elseif event == "disconnect" or event == "error" then
        S.connected = false
        S.subscribed = false
        -- CONACK 0x05 = 平台拒绝(未授权)。LuatOS C 库只打日志, 码值到不了
        -- Lua 层, 这里单独记一个 reject_reason。
        -- 不能塞进 last_err: try_connect 等满 15s 后会把它覆盖成
        -- "conack timeout", 拒绝原因就丢了(线上正是如此)。
        --
        -- 凡是 error 事件都记一条, 不能只认 conack: 域名解析失败 / TCP
        -- 建连失败同样只给事件不给码值(实测 data = "connect")。
        -- 两者混成一句 "conack timeout" 的后果是现场把"域名写错"当成
        -- "平台拒了", 照着 README 去补账号密码, 排查方向整个反了。
        --
        -- conack 来了就不再被别的 error 覆盖: 一次被拒会连收两条
        -- (先 error conack, 再 error other —— 线上实测如此), 后者是
        -- 库在拆 socket 时补发的, 语义上更弱。若让它覆盖, 页面上
        -- "平台拒绝"就变成了"连不上", 排查方向又反了。
        -- conack 成功和 reset_state 都会清掉 reject_reason, 不留残影。
        if event == "error" then
            local d = tostring(data)
            if d == "conack" or not S.reject_reason then
                if d == "conack" then
                    S.reject_reason = "平台拒绝连接(CONACK 0x05 未授权), 检查地址/端口或补用户密码/凭证密码"
                else
                    S.reject_reason = "连不上服务器(" .. d .. "): 域名解析不到或端口不通, 核对 host 拼写"
                end
            end
            -- 立刻销毁 client, 不要再等 try_connect 满 15s:
            -- broker 拒绝是毫秒级就给出结论的(实测 293ms 回 CONACK 0x05),
            -- 而 autoreconn(false) 已设、库不会重连, 留着它纯占十几 KB 堆,
            -- 还让"被拒"看起来像"没响应" —— 现场改完配置要多等一轮 15s 才生效。
            -- S.client 置 nil 同时是 try_connect 等待循环的失败判据
            destroy_client()
        end
        log.warn("iot", event, tostring(data))
    end
end

-- 能否建连: 只有"明确知道没注册"才算不能。mobile 库缺失时返回 true ——
-- 没有依据就不能拦着连接, 那是把"测不出"当成"连不上"
local function net_ready()
    -- 11-25: CSQ=99 是 3GPP 的"未知/检测不到", 和 0(未注册) 一样【连不上】。
    --   原来只挡 0, 无卡/无信号的设备可能被当成"已注册"→ 反复建客户端去撞
    --   conack timeout; 真机实测稳态被试连占到只剩 ~9KB(60 点连 uart.setup
    --   的 1KB 都拿不到)。这里只影响"要不要发起连接", 上报给平台的
    --   netRegister 字段仍走 net_registered 原算法。csq 变回真实值后
    --   下面的 wait_kickable(10000) 会自然接上, 不是一次性判定。
    --
    -- 11-26 真机补刀: 【拿不到 csq】也必须算"不能连"。
    --   无卡时 mobile 库在, 但 csq 回 nil(模组没注册/没卡), 而 mcall 的 nil
    --   和"库不存在"是同一个 nil → net_registered(nil) = true → 放行去
    --   mqtt.create。实测代价: idle 264952 → 285448(+20.5KB, 一次性且不归还),
    --   60 点分片上传当场挂在第 4/5 片(93% 水位, max 6144)。
    --   有 mobile 却量不到 csq, 就是没有"能连"的依据 —— 拦下来, 每 10s 再看。
    if not mobile then return true end
    local csq = MqttUtil.mcall(mobile, "csq")
    if type(csq) ~= "number" then return false end
    if csq == 99 then return false end
    return net_registered(csq)
end

local function try_connect()
    if not mqtt then return false, "mqtt 库不可用(需 sysplus/mqtt 组件)" end
    if type(mqtt.create) ~= "function" then return false, "mqtt.create 不可用" end
    local c = mqttcfg.load()
    local did = device_id()
    -- 18-fix: 必须有 SN 才能建连, 不再有 allow_no_sn 旁路
    if not did or did == "" then return false, "no sn" end
    S.device_id = did
    -- 凭证和 topic 都按 manual_on 取: 手动档用前端填的 user/pass/pub_topic/
    -- sub_topic, 自动档用户名留空(iot 兜底填 SN) + 首页那份 MQTT凭证密码,
    -- topic 用 PLATFORM_* 固定常量(见 mqttcfg.profile)
    local prof, terr = mqttcfg.profile(did)
    if not prof then return false, terr end
    S.pub, S.sub = prof.pub, prof.sub
    -- B 模型: clientId = "SN_"(见 default_client_id), username = 裸 SN,
    -- 密码是平台签发的凭证密码。
    -- 填了 client_id/user 才用手填值, 否则一律按平台格式兜底
    local cid = c.client_id ~= "" and c.client_id or default_client_id(did)
    S.client_id = cid
    local user = prof.user ~= "" and prof.user or did
    S.user = user
    -- Air780EP Lua 堆约 300KB, mqtt.create 需要连续块; 建连前先 GC + 记录堆
    collectgarbage("collect")
    local h1, h2 = heap_info()
    log.info("iot", "create mqtt", c.host, c.port, "heap total=" .. tostring(h1) .. " used=" .. tostring(h2))
    -- 连之前把 CONNECT 关键参数打全。平台回 CONACK 0x05(未授权)时,
    -- 现场直接对照这行看 clientId/用户名发了什么, 不用猜
    log.info("iot", string.format("connect: host=%s port=%d ssl=%s clientId=%s user=%s clean=%s",
        c.host, c.port, tostring(c.ssl), cid, user, tostring(not c.keep_session)))
    local okc, cli = pcall(mqtt.create, nil, c.host, c.port, c.ssl)
    if not okc or not cli then return false, "mqtt.create 失败: " .. tostring(cli) end
    S.client = cli
    -- 空串要传 nil: auth() 只判指针非空就认为"有用户名", 会把零长
    -- 用户名字段塞进 CONNECT 包, 部分平台(EMQX/NanoMQ)据此判未授权,
    -- 回 CONACK 0x05。绝大多数平台只认地址+端口, 不能白送一个空用户名。
    -- 但本平台(B 模型)必须带 username = {sn}, 所以 user 在上面已经兜底成 SN,
    -- 到这里必然非空, 不会触发上面那个坑
    pcall(function() cli:auth(cid, user,
                              prof.pass ~= "" and prof.pass or nil, not c.keep_session) end)
    pcall(function() cli:keepalive(60) end)
    pcall(function() cli:autoreconn(false) end)
    local okon, eon = pcall(cli.on, cli, on_mqtt)
    if not okon then
        destroy_client()
        return false, "on 失败: " .. tostring(eon)
    end
    local ok, e = pcall(cli.connect, cli)
    if not ok or not e then
        destroy_client()
        return false, "connect 失败: " .. tostring(e)
    end
    -- 等 CONNACK。client 被销毁即已失败(on_mqtt 的 error 分支会立刻销毁),
    -- 这时要立即返回真实原因: 拒绝是毫秒级结论, 等满 15s 只会让 backoff
    -- 叠加上去, 现场改完配置慢一轮才生效, last_err 还会被假写成超时
    local waited = 0
    while waited < 15000 do
        if S.connected then return true end
        if not S.client then break end
        if sys then sys.wait(100) end
        waited = waited + 100
    end
    if not S.connected then
        destroy_client()
        -- 有 reject_reason 就用它, 它比这句兜底准确得多
        return false, S.reject_reason or "conack timeout"
    end
    return true
end

local function wait_kickable(ms)
    local waited = 0
    while waited < ms do
        if not S.want_run then return end
        if S.kick_flag then S.kick_flag = false; return end
        if sys then sys.wait(200) end
        waited = waited + 200
    end
end
----------------------------------------------------------------------
-- region 1502-1567
-- U1 hello。payload 的 6 个字段照文档 V3 契约，另带两个自述字段。
-- ⚠️ 2026-12: 老平台协议退役后, 现在只剩【手动档】还会发这一帧 ——
--   进 manual 档时 ctrl 调 iot.hello() 发一次, 让用户自己的 broker 知道
--   设备上线(老行为原样保留)。platform 档的"上线"是 node.register +
--   config.report(vkboxlite_link), 不走这里。
-- 返回 true, onboardingMode / false, err
local function send_hello()
    if not S.client or not S.connected then return false, "未连接" end
    local did = device_id()
    if not did or did == "" then return false, "无 SN" end
    -- hello topic 走固定平台常量(不再可配)。上面已经判过无 SN, 这里
    -- did 一定是非空串, format 拼出来就是带 SN 的完整 topic
    local topic = string.format(cfg.PLATFORM_HELLO_TOPIC, did)
    -- topicFormat 固定 v3：自述 topic 形状，消除"平台硬编码旧版 / 固件烧新版"
    -- 漂移导致下行 topic 错位（指令全丢且无报错）。
    --
    -- onboardingMode 按当前 485 档位如实报(文档: sniff/platform/manual):
    --   sniff     → 平台跳过"对本地自建设备无效的配置快照推送"。sniff 档的
    --               寄存器表来自本地旁听推断, 平台推过来的只会是 193B 空壳
    --   platform  → 平台照常推 ConfigSnapshot(pollpull 档要的就是这个)
    --   manual    → 平台见 manual 不推配置(行为同 sniff: 用户手配档案, 平台
    --               侧不预知具体设备, 靠上报 auto-provision 补建)
    local m = get_mode()
    -- "platform" 是当前 mode 名; "pollpull" 是历史别名 (老 fskv 软切可能返回)
    local onboard = m == "sniff" and "sniff" or (m == "platform" or m == "pollpull") and "platform" or "manual"
    -- deviceId 按文档取 IMEI，取不到报 "unknown"（不报空串：平台校验
    -- gateway_imei，空串和缺字段是两回事）。不一致会被拒 hello
    local dv = MqttUtil.imei(mobile)
    if dv == "" then dv = "unknown" end
    -- ⚠️ 2026-12: 原来 sniff 档的 hello 会带 nodes(调 build_topo 拼)。
    --   老平台协议退役, sniff 不再连平台, build_topo 整段删了 —— 这条分支
    --   没有存在意义。platform 档的"上线"由 node.register + config.report
    --   承担(vkboxlite_link), manual 档按老行为发一帧不带 nodes 的 hello。
    local hello_nodes = nil
    local body_parts = {
        '{"vendor":', MqttUtil.jstr(cfg.PLATFORM_VENDOR),
        ',"model":', MqttUtil.jstr(cfg.PLATFORM_MODEL),
        ',"fwVersion":', MqttUtil.jstr(_G.VERSION or "0.0.0"),
        ',"deviceId":', MqttUtil.jstr(dv),
        ',"topicFormat":', MqttUtil.jstr("v3"),
        ',"onboardingMode":', MqttUtil.jstr(onboard),
    }
    -- 如果有 nodes, 加进 hello payload
    if hello_nodes then
        body_parts[#body_parts + 1] = ',"nodes":['
        for i = 1, #hello_nodes do
            body_parts[#body_parts + 1] = hello_nodes[i]
        end
        body_parts[#body_parts + 1] = ']'
    end
    body_parts[#body_parts + 1] = '}'
    local body = table.concat(body_parts)
    log.info("iot", string.format("hello topic=%s sn=%s imei=%s mode=%s body=%s",
        topic, did, MqttUtil.imei(mobile), onboard, body))
    local ok, err = pub(topic, body, 1)
    if not ok then return false, err end
    -- 记一下"本连接最后一次 hello 成功发送"的时间, 供 R:STAT 排查用。
    -- ⚠️ 2026-12: 原来还有"task_main 30min 周期重发"用它起算 —— 那个
    --   周期重发跟老拓扑一起退役了, 现在只当时间戳。
    S.hello_at = os.time()
    -- ⚠️ 2026-12: hello-nodes 那套(topo_sent_props / topo_ack_props)删了 ——
    --   它只在 hello 带 nodes 时才有内容, 而 sniff 档已经不发 hello 了。
    --   U4 的 ack 过滤只对 sniff 生效(build_items 里 sniff_mode 才看 ack),
    --   manual 档不受影响。
    return true, onboard
end
----------------------------------------------------------------------
-- region 1591-1807
local function subs_same(a, b)
    if not a or not b or #a ~= #b then return false end
    for i = 1, #a do
        if a[i] ~= b[i] then return false end
    end
    return true
end

local function refresh_subs()
    if not S.client or not S.connected then return end
    local want = build_subs()
    if subs_same(want, S.subs) then return end
    -- 先记账再断开: 让 on_mqtt 的 conack 分支和这里看到的是同一份诉求,
    -- 否则某一轮两边不一致会来回重连
    S.subs = want
    destroy_client()
    kick()
    log.info("iot", "subs changed by mode, reconnect: [" .. table.concat(want, " ") .. "]")
end

function task_main()
    S.want_run = true
    while S.want_run and lane() == "manual" do
        -- 拉取状态机要在未连接时也能跑(connecting 态就是等连接), 所以放分支外
        -- 12-fix-6: 推断表多出新地址 → 主动推给前端(用户 2026-10-28
        --   要求: 前端不用手动刷新推断表)。只在用户看着 sniff 面板时推
        --   (前端用 W:INFERWATCH 开关), 没人看就一个字节都不发。
        --   ⚠️ 先问 watch 再取 dirty: 没人看的时候 dirty 必须留着, 等
        --   前端打开面板时一次性推出去(表里可能已经有东西了)。
        --   放在这里而不是收帧协程里: 一次推送要拼几 KB JSON, 放进热
        --   路径就是新的碎片化来源(12-fix-5 的教训)。
        --   ⚠️ 必须放在【连接与否的分支之外】: 推给前端跟 MQTT 连没连
        --   没关系, 平台连不上时前端照样要看到新地址。
        local miw = monmod(false)      -- 没开 sniff 就没有推断表要推, 不为此加载
        if miw and miw.infer_watch() and miw.take_infer_dirty() then
            local push = _G.cmd_push_infer
            if push then pcall(push) end
        end
        if not S.connected then
            if S.hold then
                -- 上传/换配置窗口: 这一轮不试连(见 reset_state 里 hold 的说明)。
                --   已经连上的不动它 —— 稳态连接不制造那 10KB 抖动, 断开反而
                --   会影响用户正在看的平台数据
                wait_kickable(500)
            elseif net_ready() then
                S.noready = 0        -- 能连了: 把"没网"的退避计数清零
                local ok, err = try_connect()
                if not ok then
                    if err == "no sn" then
                        log.warn("iot", "no sn, skip")
                        if sys then sys.wait(10000) end
                    else
                        local is_oom = type(err) == "string" and err:lower():find("memory") ~= nil
                        local wait_s = is_oom and 30 or S.backoff
                        if is_oom then
                            -- 堆不足: 清帧缓存 + 强制 GC, 固定等 30s 再试。
                            -- mon.trim_reqs() 不能省: lastReqs 是 mon 的局部表,
                            -- collector.trim_cache() 碰不到它, 少了这句清了
                            -- 缓存照样 OOM, 只是白等 30s
                            collector.trim_cache()
                            local moom = monmod(false)
                            if moom then moom.trim_reqs() end
                            collectgarbage("collect")
                            local h1, h2 = heap_info()
                            log.warn("iot", "oom, trim+gc done, heap total=" .. tostring(h1) .. " used=" .. tostring(h2))
                        else
                            S.backoff = math.min(S.backoff * 2, 60)
                        end
                        S.last_err = err
                        wait_kickable(wait_s * 1000)
                    end
                end
            else
                -- 11-27 真机: 没有 SIM / 没注册时 net_ready() 会去问
                --   mobile.csq(), 那一下在设备上要临时占 ~6KB(自己会还)。
                --   60 点 manual 跑着时余量只有 ~16KB, 每 10 秒撞一次 ——
                --   实测跑十几分钟后自己复位一次, 落在 296K 的坏水位上。
                --   这里退避: 10s → 20s → 40s → … 封顶 5 分钟。有卡/有信号
                --   的那一次会走上面的分支并把计数清零, 不影响正常重连速度。
                local tries = (S.noready or 0) + 1
                S.noready = math.min(tries, 6)
                wait_kickable(math.min(10 * 2 ^ (tries - 1), 300) * 1000)
            end
        else
            -- cpu_percent 的忙碌占比: 每轮循环量一次干活耗时(不含 sys.wait),
            -- 攒到发 U3 时算成占比。os.clock() 在本工程里当秒级单调时钟用
            -- (见 bus/mon.lua 的配对超时), 不是 CPU 时间
            local t0 = os.clock()
            -- ⚠️ 12-fix-8 (2026-10-28): 阈值 240 → 200, 因为这条保险丝
            --   【量错了对象】—— 它量的是 collectgarbage("count")(Lua 自己
            --   记的字节数), 不是 Lua 堆池的真实用量。
            --   现场实测(12-fix-8 崩溃日志, 18:28:35):
            --     E/mem memory allocation failed total 307192, used 290368
            --     同时 census lua=213.7KB
            --   池实际用了 283.6KB, count 只报 213.7KB —— 差的那 ~70KB 是
            --   【每个对象的 GC 头 + 池块头】(现场约 1900 个对象, 一个 ~40B)
            --   再加碎片。count 永远看不到这一块。
            --   240 的阈值因此形同虚设: count 停在 213 < 240 → 保险丝一次
            --   都没触发(现场 census gc=0), 垃圾一路堆到池 98.6%, 最后连
            --   协程栈都分配不出来 → "E/user.coroutine.resume not enough
            --   memory" → VM exit → 重启。
            --   换算: 池用量 ≈ count × 1.33。阈值 200KB(count) ≈ 池 266KB
            --   ≈ 87%, 留够连续大块的余地。
            --   ⚠️ 收完垃圾不会【合并】相邻空闲块(LuatOS 分配器不合并),
            --   这条保险丝的作用是"别让池的总用量飘上去", 不是"腾出一块
            --   连续大内存" —— 后者只能靠少占常驻(见 12-fix-8 的
            --   bus/poll / iot/pullcfg 惰性 require)。
            --   10 秒最多一次, 且不在 UART 热路径上(task_main 每秒一轮),
            --   一次全回收几毫秒。
            -- 2026-11-02: 定期 trim_cache + 强制 GC, 防碎片化累积。
            --   现场 297KB/307KB(96.7%)时连 3KB 连续块都分配不出 → VM exit。
            --   每 30 秒清一次帧缓存 + 强制 GC, 把碎片合并成空闲块。
            -- 2026-11-03: 阈值 200 → 180 → 160KB。
            --   180KB 阈值下 bfail 仍=27 次/27 分钟，设备在 215KB 时开始分配失败。
            --   160KB 提前 55KB 触发 GC，给 U4 分配留出更多余量。
            if (os.clock() - (S.gc_at or -1e9)) >= 10 then
                local kb = collectgarbage("count")
                if kb > 160 then
                    collectgarbage("collect")
                    S.gc_at = os.clock()
                    S.gc_trig = (S.gc_trig or 0) + 1
                end
            end
            -- 2026-11-03: 每 15 秒定期 trim_cache + 双次强制 GC, 防碎片化累积。
            --   原 30 秒间隔太长，碎片在 30 秒内已累积到影响分配（bfail=26/22 分钟）。
            --   15 秒减少碎片累积窗口，双次 GC 提高回收率（第一次标记，第二次释放）。
            if (os.clock() - (S.trim_at or -1e9)) >= 15 then
                pcall(collector.trim_cache)
                local mtrim = monmod(false)
                if mtrim then pcall(mtrim.trim_reqs) end
                collectgarbage("collect")
                collectgarbage("collect")
                S.trim_at = os.clock()
                local h1, h2 = heap_info()
                log.info("iot", "periodic trim+gc, heap total=" .. tostring(h1) .. " used=" .. tostring(h2))
            end
            refresh_subs()
            local c = mqttcfg.load()
            local pub_meta = should_pub_meta()
            -- U4 始终跑: manual 走用户 pub_topic
            -- idle 模式由 publish() 内部 get_mode() 短路,
            -- collector.dataCache 残留历史数据不应当上送平台
            -- ⚠️ 2026-12: pub_platform / pub_topo 两个闸门删了 —— 老平台的
            --   U1/U2/U3/U5/U6/U7 那一整套(拓扑/keepalive/平台下行)退役,
            --   task_main 现在只管 manual 档的 U4 + U2 meta + U3 资源。
            -- ⚠️ 12-fix-4 (2026-10-28): 节奏统一交给 pubsched。
            --   原来这里是:
            --     local due = false
            --     if c.interval_s > 0 then due = (os.time() - S.last_pub) >= c.interval_s
            --     else due = S.dirty end
            --     if S.dirty then due = true end      ← 这行把 interval_s 架空了
            --   S.dirty 由 collector 每存一个数据点就置位, sniff 档下总线
            --   一直在跑 → 永远脏 → 每秒发一次全量(现场实测 0.8 次/秒)。
            --   现在: 脏只表示"有东西要发", 还要过 30 秒闸门才真发。
            --   interval_s 的兜底重发由 pubsched.due(ch, fallback_s) 负责。
            if pubsched.due("prop", c.interval_s) then publish() end
            -- 把这一轮的干活耗时记进 busy, 区间长度记进 span。span 与 busy
            -- 必须同一轮清零, 否则占比会越算越小
            S.busy_s = (S.busy_s or 0) + (os.clock() - t0)
            S.span_s = (S.span_s or 0) + (os.clock() - t0) + 1.0
            -- U2 元数据帧 (不带 nodes, 走 /sys/thing/gw/info/post/{sn}):
            --   manual 模式也发 (用户需求, 2026-10-13): 触发条件是用户在 W:MQTT
            --   填了连接信息 + MQTT 连上, 发到用户 broker (跟 manual 一样可填,
            --   填 dz.voltkun.com 时平台也收到, 填自家 broker 时平台收不到
            --   也不影响其他功能)
            --   记录 2: 指纹变就发, 跟 sniff/platform 一致; 同时加 c.interval_s
            --   兜底 (默认 2min), 指纹长时间没变也定期重发一次, 跟 U3/U4 共享
            --   idle 模式不发: 切回 idle 设备已退场, 继续发会污染平台档案
            if pub_meta then
                local msig = meta_sig()
                -- ⚠️ 12-fix-4: 指纹变了只是"有东西要发", 还要过 30 秒闸门。
                --   原来 (msig ~= S.meta_sig) 直接就发了 —— 而 csq 摘掉之前
                --   指纹里含 csq, 信号强度一变就发一帧(现场实测每 10~20 秒
                --   一帧, 每次都是 csq 29→27→30→28→26 牵着走)。
                if msig and msig ~= S.meta_sig then pubsched.changed("meta") end
                if pubsched.due("meta", c.interval_s) then
                    local ok, e = send_meta()
                    if ok then
                        S.meta_sig = msig
                        S.meta_at = os.time()
                        pubsched.sent("meta")
                        log.info("iot", "gw meta posted: " .. (msig or "due " .. c.interval_s))
                    else
                        log.info("iot", "gw meta skip: " .. tostring(e))
                    end
                end
            end
            -- U3 网关资源上报: manual 也发(与 U2 meta 同闸门, idle 不发)
            if pub_meta and (os.time() - (S.res_at or 0)) >= c.interval_s then
                send_gw_res()
            end

            -- 12-fix-4: 每 30 秒一行结构普查(见 census() 上面的说明)
            if (os.clock() - (S.census_at or -1e9)) >= 30 then
                S.census_at = os.clock()
                local cok, cerr = pcall(census)
                if not cok then log.warn("iot", "census failed: " .. tostring(cerr)) end
            end
            if sys then sys.wait(1000) end
            -- LBS 定位: 30 分钟一次. 避开免费版频率限制(官方 4h-2min 不一致,
            -- 30min 足够稳). lbs_request 失败保留旧 S.lbs (或 nil), 指纹不变
            -- 不会触发发 U2 (成功后指纹变, 自动发)
            if lbsLoc2 and (os.time() - (S.lbs_at or 0)) >= 1800 then
                local r = lbs_request()
                S.lbs_at = os.time()
                if r then S.lbs = r end
            end
            -- ⚠️ 2026-12: 原来这里还有一段 hello 的"连接后补发"(每轮循环
            --   判一次, 给 platform/sniff 档补一帧 hello)。那段代码在
            --   if pub_platform 块里, 跟拓扑一起退役了:
            --     platform 档的"上线"现在是 node.register + config.report
            --       (vkboxlite_link 在连上后自己发);
            --     sniff 档不再连平台;
            --     manual 档的 hello 由 ctrl 进档时那次 iot.hello() 发。
        end
    end
end

-- ============================================================
-- exports for iot.lua
-- ============================================================

-- raw kick: drop the client and reconnect on the next loop
-- ⚠️ 用 `kick = function` 而不是 `local function kick`: 上面已经前向声明了
--   local kick, 这里再 local 一遍会【遮蔽】它 —— 前面的调用点拿到的是那个
--   还没赋值的 local(nil), 运行时报 "attempt to call a nil value"。
kick = function()
    destroy_client()
    S.backoff = 1
    S.kick_flag = true
end

function M.publish() return publish() end
function M.task_main() return task_main() end
function M.kick() kick() end
function M.is_connected() return S.connected == true end
function M.build_subs() return build_subs() end
function M.hello() return send_hello() end
function M.destroy_client() destroy_client() end

-- hold window (big config upload): stop the uplink, keep the session
function M.hold(on)
    on = on and true or false
    if S.hold == on then return end
    S.hold = on
    if on then
        -- upload/config window: tear the client down (the session itself
        -- costs ~10KB of Lua heap, and a connected session is what the
        -- platform sees as "the device is still talking");
        destroy_client()
    else
        S.backoff = 1
        S.kick_flag = true
    end
    log.info("iot", "manual hold=" .. tostring(on))
end

return M
