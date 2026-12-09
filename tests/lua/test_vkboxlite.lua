--[[
test_vkboxlite.lua —— $vkbox/v1 编解码单测

用【平台真报文】跑: docs/samples/config-apply-node60.json
  (2026-12-02 真机下发, 11037B, 节点级 60 点)
文件读不到时(比如模拟器暂存目录)退回合成报文, 核心断言不跳过。

验什么:
  1. 解析: 60 行、地址 0..59、uint16、串口参数、设备 addr、targetVersion/baseRevision;
  2. 生成: node.register 60 点 ≈ 8.4KB, telemetry 60 条, result 回执, envelope 信封;
  3. 兼容: 网关级形状(deviceTSL / interfaceName / serialPort / parity:"none")也要能解析。

跑法(仓库根):  tools\run_lua_tests.bat test_vkboxlite.lua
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

local vkboxlite = require "iot/vkboxlite"

-- ---------- 真报文 ----------
local body
local f = io and io.open and io.open("docs/samples/config-apply-node60.json", "rb")
if f then
    body = f:read("*a")
    f:close()
    print(string.format("样本: docs/samples/config-apply-node60.json (%d B)", #body))
else
    print("样本: 读不到文件, 用合成报文")
end

if not body then
    local p = {}
    for i = 0, 59 do
        p[#p + 1] = string.format(
            '{"id":"A%d","name":"A%d","dataType":"integer","isReadonly":true,"unit":"","decimals":0,' ..
            '"modbus":{"slave":1,"address":%d,"quantity":1,"functionCode":3,"dataType":"ushort"}}', i + 1, i + 1, i)
    end
    body = '{"protocolVersion":1,"operation":"config.apply","payload":{"targetVersion":1,"baseRevision":12,' ..
        '"scope":["node:VL20061117001-1"],"configSnapshot":{"targeted":true,' ..
        '"tsl":{"name":"ts_point","properties":[' .. table.concat(p, ",") .. ']},' ..
        '"commInterfaces":[{"name":"rtu__dev_ttyS1","type":"mbRTUClient","enable":true,' ..
        '"param":{"portName":"/dev/ttyS1","baudRate":9600,"dataBits":8,"stopBits":1,"parity":"N"}}],' ..
        '"devices":[{"name":"VL20061117001-1","protocol":"modbus","comm":"rtu__dev_ttyS1",' ..
        '"addr":"1","tslName":"ts_point"}]},"deleteResourceIds":[],"takeover":true}}'
end

local p, err = vkboxlite.parse_config_apply(body)
ok(p ~= nil, "解析失败: " .. tostring(err))
if not p then os.exit(1) end

eq(p.props_n, 60, "点表行数")
eq(p.targetVersion, 1, "targetVersion")
eq(p.baseRevision, 12, "baseRevision")
eq(p.takeover, true, "takeover")
eq(p.targeted, true, "targeted(节点级)")
eq(p.scope[1], "node:VL20061117001-1", "scope[1]")

eq(p.props[1].addr, 0, "第 1 行地址")
eq(p.props[60].addr, 59, "第 60 行地址")
eq(p.props[1].dtype, "uint16", "ushort -> uint16")
eq(p.props[1].name, "A1", "第 1 行 name")
eq(p.props[1].count, 1, "第 1 行 count")

eq(p.comm and p.comm.port, "/dev/ttyS1", "串口 portName")
eq(p.comm and p.comm.baud, 9600, "波特率")
eq(p.comm and p.comm.databits, 8, "数据位")
eq(p.comm and p.comm.stopbits, 1, "停止位")
eq(p.comm and p.comm.parity, 0, "parity N -> 0")
eq(p.devices[1] and p.devices[1].addr, "1", "设备从站地址")
eq(p.devices[1] and p.devices[1].comm, "rtu__dev_ttyS1", "设备 comm")

-- 节点级 60 点折成 cfg.normalize_poll 能吃的表(platform apply 落盘主路径)
local pc = vkboxlite.to_poll(p, { baud = 4800, interval_ms = 5000, timeout_ms = 500 })
eq(pc.baud, 9600, "to_poll 节点级 baud")
eq(pc.slave, 1, "to_poll 节点级 slave")
eq(#pc.regs, 60, "to_poll regs 60")
eq(pc.regs[60].name, "A60", "to_poll 第 60 行 name")
local cfgmod = require "cfg"
local npc, nperr = cfgmod.normalize_poll(pc, true)
ok(npc ~= nil, "normalize_poll 接受平台点表: " .. tostring(nperr))
if npc then eq(#npc.regs, 60, "normalize 后 60 行") end

-- ---------- 生成 ----------
local reg = vkboxlite.payload_node_register({
    nodeKey = "nk-1", deviceName = "从站1", commName = "rtu1",
    slaveAddr = 1, rows = p.props, revision = "rev-test",
})
ok(#reg > 7000 and #reg < 12000,
    string.format("node.register 体积应 ~8.4KB, 实际 %dB", #reg))
eq(select(2, reg:gsub('"id":', "")), 60, "node.register 属性条数")
eq(select(2, reg:gsub("{", "")), select(2, reg:gsub("}", "")), "node.register 花括号配平")
ok(reg:find('"dataType":"ushort"', 1, true) ~= nil, "uint16 回写成 ushort")
ok(reg:find('"owner":"platform"', 1, true) ~= nil, "owner=platform")

local items = {}
for i = 1, 60 do
    items[i] = { id = "A" .. i, value = i * 1.5, sampledAt = 1793600000000 + i }
end
local tel = vkboxlite.telemetry({ bindingId = "b-1", now = 1000 }, "nk-1", items)
eq(select(2, tel:gsub('"quality":"good"', "")), 60, "telemetry 条数")
ok(tel:find('"value":1.5', 1, true) ~= nil, "value 保留小数")
ok(tel:find('"value":null', 1, true) == nil, "没有异常值")

local res = vkboxlite.result({ requestId = "rq-1", bindingId = "b-1" },
    { appliedVersion = 1, actualRevision = 12 })
ok(res:find('"status":"applied"', 1, true) ~= nil, "result status")
ok(res:find('"actualRevision":12', 1, true) ~= nil, "result actualRevision")
ok(res:find('"requestId":"rq-1"', 1, true) ~= nil, "result requestId")

local env = vkboxlite.envelope("config.report",
    { bindingId = "b-1", credentialVersion = 3, now = 1793600000, reqId = "rq-x" },
    vkboxlite.payload_config_report({ actualRevision = 12, appliedVersion = 12, generation = 3 }))
ok(env:find('"issuedAt":1793600000', 1, true) ~= nil, "envelope issuedAt")
ok(env:find('"expiresAt":1793600300', 1, true) ~= nil, "envelope expiresAt(默认 300s)")
ok(env:find('"credentialVersion":3', 1, true) ~= nil, "envelope credentialVersion")
-- 2026-12-08: config.report 的请求体必须是文档那套键。之前拼的是平台【应答】的键
--   (reportedRevision/desiredVersion/…), 平台照样回 applied/OK, 但设备版本根本没
--   送到 —— 平台 reportedRevision 一直空、syncState 卡 pending_remote。
ok(env:find('"payload":{"preconfigurationSupported":true,"actualRevision":12,'
    .. '"appliedVersion":12,"resources":[],"generation":3}}', 1, true) ~= nil,
    "config.report 请求体 = 文档字段")
ok(env:find('"reportedRevision"', 1, true) == nil, "不许再把平台应答字段当请求发")
ok(env:find('"locallyModified"', 1, true) == nil, "不许再把平台应答字段当请求发(2)")

-- 2026-12-08 真机: requestId 的字符集是合同硬约束, 不许带点。
--   以前拿 operation 名当前缀 -> "node.register-…" / "config.report-…" 全被
--   平台拒: {"requestId":null,"operation":null,"status":"rejected",
--   "code":"INVALID_MESSAGE","payload":{"message":"requestId 非法 (合同 idCharset)"}}
--   后果是 node.register / config.report 从来没被受理过。
do
    local rid = vkboxlite.req_id("node.register", 1793600000)
    ok(rid:find("%.", 1) == nil, "requestId 不许带点(合同 idCharset)")
    ok(rid:find("^node%-register%-%x+%-%d+$") ~= nil, "点被换成 '-' 且格式不变: " .. rid)
    -- 不显式给 reqId 时, 前缀就是 operation 名 -> 必须同样净化
    local env2 = vkboxlite.envelope("config.report",
        { bindingId = "b-1", credentialVersion = 3, now = 1793600000 },
        vkboxlite.payload_config_report({ actualRevision = 12, appliedVersion = 12, generation = 3 }))
    ok(env2:find('"requestId":"config%-report%-%x+%-%d+"') ~= nil,
        "config.report 的 requestId 也不许带点")
end

-- receipt.query: 连上问一次"平台收到我的数据没有"
local rq = vkboxlite.frame_receipt_query(
    { bindingId = "b-1", credentialVersion = 3, reqId = "rq-r1" }, 1793600000)
ok(rq:find('"operation":"receipt.query"', 1, true) ~= nil, "receipt.query operation")
ok(rq:find('"payload":{}}', 1, true) ~= nil, "receipt.query 空 payload")
ok(rq:find('"issuedAt":1793600000,"expiresAt":1793600300', 1, true) ~= nil,
    "receipt.query 时间窗 300s")

eq(vkboxlite.topic("b-1", 1, "telemetry", "nk-1"),
    "$vkbox/v1/b/b-1/c/1/telemetry/nk-1", "telemetry topic")
eq(vkboxlite.topic("b-1", 1, "result"), "$vkbox/v1/b/b-1/c/1/result", "result topic")

-- ---------- 网关级形状兼容 ----------
local gw = '{"protocolVersion":1,"operation":"config.apply","payload":{"targetVersion":12,"baseRevision":0,' ..
    '"scope":["node:1"],"configSnapshot":{"commInterfaces":[{"interfaceName":"1",' ..
    '"interfaceType":"mbRTUClient","enabled":1,"param":{"parity":"none","unitId":3,"timeout":3000,' ..
    '"baudRate":"9600","dataBits":"8","stopBits":"1","serialPort":"1"}}],' ..
    '"collInterfaces":[{"pollPeriod":2,"offlinePeriod":300}],' ..
    '"deviceTSL":[{"id":"T1","name":"温度","modbus":{"slave":3,"address":100,"quantity":1,' ..
    '"functionCode":3,"dataType":"short"}}],"reportServices":[]},"deleteResourceIds":[]}}'

local g = vkboxlite.parse_config_apply(gw)
ok(g ~= nil, "网关级解析失败")
if g then
    eq(g.props_n, 1, "网关级行数")
    eq(g.targeted, false, "网关级没有 targeted")
    eq(g.props[1].addr, 100, "网关级地址")
    eq(g.props[1].dtype, "int16", "short -> int16")
    eq(g.props[1].name, "T1", "中文 name 兜底成 id")
    eq(g.comm.port, "1", "serialPort 别名")
    eq(g.comm.parity, 0, "parity none -> 0")
    eq(g.comm.unitId, 3, "unitId")
    eq(g.poll and g.poll.period, 2, "pollPeriod")
    local c = vkboxlite.to_poll(g, { baud = 4800, slave = 9, interval_ms = 5000 })
    eq(c.interval_ms, 2000, "pollPeriod -> interval_ms")
    eq(c.parity, 0, "to_poll parity")
end

-- ---------- revision 稳定 ----------
eq(vkboxlite.revision(p.props), vkboxlite.revision(p.props), "revision 同内容同值")
ok(vkboxlite.revision(p.props) ~= "", "revision 非空")

if fails > 0 then
    print(string.format("FAIL: 共 %d 项", fails))
    os.exit(1)
end
print("[PASS] test_vkboxlite")
