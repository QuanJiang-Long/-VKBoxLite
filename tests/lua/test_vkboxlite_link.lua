--[[
test_vkboxlite_link.lua —— $vkbox/v1 接入层单测（不连网、不碰真 flash）

验什么:
  1. 绑定凭据: k=v 落盘/回读一致，密码里的 = 和数字形态不被吃掉；
  2. 下行分发: 真报文 config.apply → 回 result（applied / actualRevision）；
  3. 幂等: 同一 requestId 重投不重复落盘；
  4. 失败面: on_apply 拒绝 → status=failed，code=APPLY_FAILED；
  5. config.get → request 面的 config.report；
  6. telemetry 拼串与 publish 调用参数。

跑法(仓库根):  tools\run_lua_tests.bat test_vkboxlite_link.lua
]]

local fails = 0
local function eq(a, b, what)
    if a ~= b then
        print(string.format("FAIL: %s (期望 %s, 实际 %s)", what, tostring(b), tostring(a)))
        fails = fails + 1
    end
end
local function ok(c, what)
    if not c then
        print("FAIL: " .. what)
        fails = fails + 1
    end
end

-- ---------- 假 fskv / 时钟 ----------
local store = {}
local fake_fskv = {
    get = function(k) return store[k] end,
    set = function(k, v) store[k] = v; return true end,
    save = function() return true end,
}
local T = 1793600000

local link = require "iot/vkboxlite_link"
link._set_deps({ fskv = fake_fskv, now = function() return T end })

-- ---------- 1. 绑定凭据 ----------
local b = {
    host = "dz.voltkun.com", port = 8883, ssl = true,
    clientId = "gw_2027_x", username = "u-1",
    password = "ab=c12==",       -- 密码里带 =
    bindingId = "c7fa4a07-52d8-4546-a47f-9ceeec27246e",
    nodeKey = "nk-1", credVer = 2, nodeSn = "VL20061117001-1",
    revision = 12, appliedVersion = 11,
}
ok(link.set_binding(b), "set_binding 应成功")
local got = link.load_binding(true)
eq(got.password, "ab=c12==", "密码里的 = 要原样保留")
eq(got.ssl, true, "ssl 布尔回读")
eq(got.port, 8883, "port 数字回读")
eq(got.credVer, 2, "credVer 数字回读")

-- 数字形态的密码不能被 tonumber 吃掉
local b2 = {}
for k, v in pairs(b) do b2[k] = v end
b2.password = "12345678"
ok(link.set_binding(b2), "数字密码 set_binding")
eq(link.load_binding(true).password, "12345678", "数字密码保持字符串")

-- 缺关键字段必须拒
local bad = { host = "h", port = 1, clientId = "c" }
ok(not link.set_binding(bad), "缺 bindingId/nodeKey 应拒")

-- 自检用的 config.apply: 造出来必须能被自己的解析器吃下去
-- (形状跟平台下发的真报文一致, 不一致的话自检就是自说自话)
-- ⚠️ 2026-12-04: build_self_test 必须【一次拼包】(parts 表 + 一次 table.concat)。
--   两段拼(先拼 property 再 table.concat 再套信封)会让峰值要 ~32KB 连续空间,
--   而平台下发的真报文是一次到位的 11KB —— 自检比真实链路苛刻, 测出来的
--   失败会误导人(真机 2026-12-04: "alloc 10308" 就是这么来的)。
local selBody = link.build_self_test({ bindingId = "b-sel", credVer = 3, nodeSn = "VL20261012001-1", slave = 1 }, 60)
ok(selBody ~= nil, "build_self_test 造出报文")
if selBody then
  -- 报文长度就是"平台那一份"的量级(60 点 ≈ 10KB); 要是哪天变成两倍, 说明
  --   又有人把 property 拼了两遍
  ok(#selBody > 9000 and #selBody < 13000, "自检报文长度在 9KB~13KB(一次拼包, 没重复)")
  local vkboxlite = require "iot/vkboxlite"
  local sp = vkboxlite.parse_config_apply(selBody)
  ok(sp ~= nil, "自检报文能被 parse_config_apply 解析")
  if sp then
    eq(sp.props_n, 60, "自检报文 60 个点")
    eq(sp.props[1].name, "A1", "自检第 1 点名字")
    eq(sp.props[60].name, "A60", "自检第 60 点名字")
    eq(sp.props[60].addr, 59, "自检第 60 点地址")
    eq(sp.comm and sp.comm.baud, 9600, "自检串口波特率")
    eq(sp.devices[1] and sp.devices[1].addr, "1", "自检从站地址")
    eq(sp.takeover, true, "自检是 takeover 形状")
  end
end

-- node.register 报文: 造一次并缓存, 之后只重发(不重造)
-- ⚠️ 2026-12-07: 真机 2026-12-07 v10: iot.set_manual 里造报文的代码抛了异常,
--   被 ctrl 的 pcall 吞掉 -> set_manual 的尾巴(日志)没打, 注册报文也没备好,
--   平台看到的是 rows=0。这里用 60 个点真造一遍, 把"造得出"钉住。
local regRows = {}
for i = 1, 60 do
    regRows[i] = {
        id = "A" .. i, name = "A" .. i, addr = i - 1, count = 1, dtype = "uint16",
        alias = "A" .. i, unit = "", decimals = 0,
    }
end
local pok, perr = pcall(function()
    return link.prepare_node_register(regRows, "rev-1")
end)
ok(pok, "prepare_node_register 不抛异常")
if pok then
    ok(perr == true or perr == nil, "prepare_node_register 返回成功")
    ok(link.node_register_ready() == true, "备好之后 node_register_ready() 为真")
    eq(link.node_register_rows(), 60, "缓存里记着 60 个点")
    -- 缓存好了以后 publish 不该再重造: rows 传 nil 也得能发
    local qok = pcall(function() return link.publish_node_register(nil, nil) end)
    ok(qok, "publish_node_register 用缓存(rows=nil)不抛异常")
end

-- 一次拼包 frame_node_register 必须和 "payload + envelope" 逐字节一致:
-- 平台收到的是同一份报文, 只是设备侧少了一次 8KB 的临时串
do
    local codec = require "iot/vkboxlite"
    local ctx = { bindingId = "b-x", credentialVersion = 3, reqId = "r-1", now = 1765000000 }
    local node = {
        nodeKey = "nk-1", deviceName = "VL20261012001-1", commName = "rtu1",
        slaveAddr = 1, rows = regRows, revision = "rev-1",
    }
    local twoStep = codec.envelope("node.register", ctx, codec.payload_node_register(node))
    local oneShot = codec.frame_node_register("node.register", ctx, node)
    eq(oneShot, twoStep, "frame_node_register 与 payload+envelope 逐字节一致")
    ok(#oneShot > 7000, "60 点注册帧是 7KB 以上(真报文量级)")
end

-- 兼容 .local/pair_*.json 的字段名: url/secret/credentialVersion
local alias = {
    url = "wss://dz.voltkun.com/mqtt", secret = "s-1",
    clientId = "vkbox-x-c1", username = "gwc_x",
    bindingId = "b-alias", nodeKey = "nk-1", credentialVersion = 3,
}
ok(link.set_binding(alias), "url/secret 别名 set_binding")
local ga = link.load_binding(true)
eq(ga.host, "dz.voltkun.com", "url -> host")
eq(ga.port, 1883, "url 无端口 -> 1883")
eq(ga.password, "s-1", "secret -> password")
eq(ga.credVer, 3, "credentialVersion -> credVer")

-- 恢复成测试用的绑定
ok(link.set_binding(b), "恢复绑定")

-- ---------- 2. 真报文 config.apply ----------
local body
local f = io and io.open and io.open("docs/samples/config-apply-node60.json", "rb")
if f then
    body = f:read("*a")
    f:close()
    print(string.format("样本: config-apply-node60.json (%d B)", #body))
else
    print("样本: 读不到文件, 跳过真实 config.apply 分支")
end

if body then
    local calls = 0
    local last_parsed
    link.S.on_apply = function(p)
        calls = calls + 1
        last_parsed = p
        return true, nil, 12
    end

    local topic = "$vkbox/v1/b/" .. b.bindingId .. "/c/2/command"
    local ot, op, act = link.on_frame(topic, body)
    eq(act, "apply", "动作应为 apply")
    eq(calls, 1, "on_apply 调用一次")
    eq(last_parsed.props_n, 60, "交给落盘的是 60 行")
    eq(ot, "$vkbox/v1/b/" .. b.bindingId .. "/c/2/result", "回执 topic")
    ok(op and op:find('"status":"applied"', 1, true) ~= nil, "回执 status=applied")
    ok(op and op:find('"actualRevision":12', 1, true) ~= nil, "回执 actualRevision")
    ok(op and op:find('"appliedVersion":1', 1, true) ~= nil, "回执 appliedVersion")
    ok(op and op:find('"operation":"config.apply"', 1, true) ~= nil, "回执 operation")

    -- 3. 同一 requestId 重投 → 不重复落盘
    local ot2, op2, act2 = link.on_frame(topic, body)
    eq(act2, "dup", "重投动作应为 dup")
    eq(calls, 1, "重投不得再调 on_apply")
    eq(op2, op, "重投回同一份回执")

    -- 4. 落盘失败
    link.S.last_apply_id, link.S.last_apply_res = nil, nil
    link.S.on_apply = function() return false, "not enough memory" end
    local _, op3, act3 = link.on_frame(topic, body)
    eq(act3, "apply", "失败也走 apply 分支")
    ok(op3 and op3:find('"status":"failed"', 1, true) ~= nil, "失败回执 status=failed")
    ok(op3 and op3:find('"code":"APPLY_FAILED"', 1, true) ~= nil, "失败回执 code")
    ok(op3 and op3:find("not enough memory", 1, true) ~= nil, "失败原因带回 detail")

    -- 5. 非 command 面
    local _, _, act4 = link.on_frame("$vkbox/v1/b/x/c/1/request", body)
    eq(act4, "topic", "request 面不算下行指令")
    -- 5b. response 面 = 平台对我们 RPC 的应答(2026-12-08 新增, 以前根本没订)    link.S.last_rpc, link.S.desired_version, link.S.reported_rev = nil, nil, nil
    local _, _, actr = link.on_frame("$vkbox/v1/b/" .. b.bindingId .. "/c/2/response",
        '{"protocolVersion":1,"requestId":"rq-1","operation":"config.report","status":"applied",'
        .. '"code":"OK","payload":{"reportedRevision":1001,"appliedVersion":12,"desiredVersion":12,'
        .. '"locallyModified":false}}')
    eq(actr, "resp", "response 面只记录不回帧")
    eq(link.S.last_rpc, "config.report", "记下最后一条应答的 operation")
    eq(link.S.last_rpc_status, "applied", "记下 status")
    eq(link.S.desired_version, 12, "记下平台要的版本")
    eq(link.S.reported_rev, 1001, "记下平台收到的内容版本")
    -- receipt.query 应答里的收数证据
    link.on_frame("$vkbox/v1/b/" .. b.bindingId .. "/c/2/response",
        '{"operation":"receipt.query","status":"applied","code":"OK","payload":'
        .. '{"lastTelemetryAt":1796696703,"historyState":"not_required",'
        .. '"nodes":[{"nodeKey":"nk-1","state":"registered"}]}}')
    eq(link.S.last_rpc, "receipt.query", "receipt.query 也走同一条记录")
    -- 子 topic: command/<nodeKey> 也认
    link.S.last_apply_id, link.S.last_apply_res = nil, nil
    link.S.on_apply = function() return true, nil, 12 end
    local _, _, act5 = link.on_frame(topic .. "/nk-1", body)
    eq(act5, "apply", "command/<nodeKey> 应受理")
end

-- ---------- 6. config.get ----------
link.S.last_apply_id = nil
local ot6, op6, act6 = link.on_frame(
    "$vkbox/v1/b/" .. b.bindingId .. "/c/2/command",
    '{"protocolVersion":1,"requestId":"rq-9","operation":"config.get","payload":{}}')
eq(act6, "report", "config.get 应回 report")
eq(ot6, "$vkbox/v1/b/" .. b.bindingId .. "/c/2/request", "report 走 request 面")
ok(op6 and op6:find('"operation":"config.report"', 1, true) ~= nil, "report operation")
ok(op6 and op6:find('"actualRevision":12', 1, true) ~= nil, "actualRevision")
ok(op6 and op6:find('"appliedVersion":1', 1, true) ~= nil,
    "appliedVersion = 上次应用的 targetVersion(前面那轮 config.apply 落的是 1)")

-- ---------- 6b. semantic.apply: 只回执, 不许动任何设备状态 ----------
-- 真机原文(2026-12-07): payload.generation + items[].points[].{id,label,unit}
--   设备侧不需要改: 遥测只发 id+value, label/unit 是平台自己的显示数据;
--   更不能拿 label 去改 row.name(node.register 拿它当 id 报)。
do
    local before_n = link.S.semantic_n or 0
    local ot, op, act = link.on_frame(
        "$vkbox/v1/b/" .. b.bindingId .. "/c/2/command",
        '{"protocolVersion":1,"requestId":"rq-sem-1","bindingId":"' .. b.bindingId
        .. '","credentialVersion":2,"operation":"semantic.apply","payload":{"generation":0,'
        .. '"items":[{"nodeKey":"nk-1","points":[{"id":"A1","label":"温度","unit":"℃"}]}]}}')
    eq(act, "semantic", "semantic.apply 应回执")
    eq(ot, "$vkbox/v1/b/" .. b.bindingId .. "/c/2/result", "回执走 result 面")
    ok(op and op:find('"operation":"semantic.apply"', 1, true) ~= nil, "回执 operation")
    ok(op and op:find('"status":"applied"', 1, true) ~= nil, "回执 status=applied")
    ok(op and op:find('"generation":0', 1, true) ~= nil, "把帧里的 generation 原样带回去")
    eq(link.S.semantic_n or 0, before_n + 1, "计数 +1")
    -- 不认的命令仍然不受理(并把全文留给日志)
    local _, _, act2 = link.on_frame(
        "$vkbox/v1/b/" .. b.bindingId .. "/c/2/command",
        '{"protocolVersion":1,"requestId":"rq-x","operation":"whatever.apply","payload":{}}')
    eq(act2, "ignore", "不认的命令仍 ignore")
end

-- ---------- 7. telemetry ----------
local cap = {}
link.S.cli = { publish = function(_, t, p, q) cap[#cap + 1] = { t, p, q }; return true end }
link.S.connected = true
local ok7 = link.publish_telemetry({ { id = "A1", value = 1, sampledAt = T * 1000 } }, "nk-1")
ok(ok7, "telemetry publish 应成功")
eq(#cap, 1, "publish 调用一次")
eq(cap[1][1], "$vkbox/v1/b/" .. b.bindingId .. "/c/2/telemetry/nk-1", "telemetry topic")
eq(cap[1][3], 1, "telemetry QoS1")
ok(cap[1][2]:find('"id":"A1"', 1, true) ~= nil, "telemetry item")

-- node.register
local rows = { { addr = 0, count = 1, dtype = "uint16", name = "A1", alias = "A1" } }
ok(link.publish_node_register(rows, "abc"), "node.register publish 应成功")
eq(#cap, 2, "publish 第二次")
ok(cap[2][2]:find('"operation":"node.register"', 1, true) ~= nil, "node.register operation")

-- 未连接时发布一律失败
link.S.connected = false
ok(not link.publish_telemetry({}, "nk-1"), "断线不得发布")

-- ---------- 8. 注册报文的时间窗(2026-12-08 真机根因) ----------
-- 真机日志: pub request 8301B t=850015944s前 —— 注册报文是【开机 0.73s】造的, 那时
--   RTC 还在 2000-01-01(NTP 2.3s 才对时), 平台判 INVALID_MESSAGE; 而"重试只重发
--   缓存"会让它一直死到重启。现在发之前查两道: 时钟没对不发、签得超过 240s 重造。
do
    local t0 = 1793600000
    link.S.connected = true
    link._set_deps({ now = function() return t0 end })
    ok(link.prepare_node_register(rows, "abc"), "按 T 签一份注册报文")
    ok(link.publish_node_register(nil, nil), "同一分钟发得出去")
    link._set_deps({ now = function() return t0 + 600 end })
    local okp, errp = link.publish_node_register(nil, nil)
    ok(not okp, "签过 10 分钟后不许再发(expiresAt 早过了)")
    eq(errp, "stale", "拒发要报 stale, 调用方据此补 rows 重造")
    ok(link.publish_node_register(rows, "abc"), "给了 rows 就现造一份, 能发")
    -- 开机 0.73s: RTC 还是 2000-01-01 —— 签出来平台不认, 一律不发
    link._set_deps({ now = function() return 946684800 end })
    ok(not link.publish_node_register(rows, "abc"), "时钟没对(2000 年)不许签/发")
    link._set_deps({ now = function() return os.time() end })
    link.S.connected = false
end

if fails > 0 then
    print(string.format("FAIL: 共 %d 项", fails))
    os.exit(1)
end
print("[PASS] test_vkboxlite_link")
