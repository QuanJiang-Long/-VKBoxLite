























local util = require "util"
local vkboxlite = require "iot/vkboxlite"

local log = util.log()
local M = {}





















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








local function reserve_refresh()
local t = os.time()
if last_refresh and t - last_refresh < 60 then return end
last_refresh = t


reserve_release()
end






local function reserve_boot_take()
local ok, n = reserve_take(RESERVE_N)
if ok then
log.info("vkboxlite", "预留块", n, "B 已占(下行报文进不来时的落点)")
end
end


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



local CLOCK_MIN = 1600000000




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




last_op = nil, last_op_len = 0, last_op_head = nil,
apply_tried = false,    -- 这一轮跑过落盘(成不成都算), _run 里据此回收
}
M.S = S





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


function M.set_binding(t)
if type(t) ~= "table" then return false, "not table" end

if (not t.password or t.password == "") and t.secret then t.password = t.secret end
if (not t.username or t.username == "") and t.user then t.username = t.user end
if not t.credVer and t.credentialVersion then t.credVer = t.credentialVersion end
if (not t.clientId or t.clientId == "") and t.client_id then t.clientId = t.client_id end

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





last_rpc = S.last_rpc, last_rpc_status = S.last_rpc_status, last_rpc_code = S.last_rpc_code,
desired_version = S.desired_version, reported_rev = S.reported_rev,
connected = S.connected, subscribed = S.subscribed,
tries = S.tries, last_err = S.last_err,
rx = S.rx, tx = S.tx, applied = S.applied, failed = S.failed,

last_op = S.last_op, last_op_len = S.last_op_len, last_op_head = S.last_op_head,

topics = (b.bindingId ~= nil) and topics(b) or nil,
}
end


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




function M.on_frame(topic, payload, holder)
if type(topic) ~= "string" or type(payload) ~= "string" or payload == "" then
return nil, nil, "bad"
end
local b = M.load_binding()
if not b or not b.bindingId then return nil, nil, "unbound" end
local t = topics(b)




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


if st ~= "applied" then
log.warn("vkboxlite", "应答全文(" .. #payload .. "B): " .. payload:sub(1, 240))
end
return nil, nil, "resp"
end


if topic ~= t.cmd and topic:sub(1, #t.cmd + 1) ~= t.cmd .. "/" then
return nil, nil, "topic"
end
S.rx = S.rx + 1

local op = payload:match('"operation"%s*:%s*"([%w%.%-_]+)"')
local reqId = payload:match('"requestId"%s*:%s*"([^"]*)"')


S.last_op = op or "(无 operation 字段)"
S.last_op_len = #payload
S.last_op_head = payload:sub(1, 160)

if op == "config.apply" then

if reqId and reqId == S.last_apply_id and S.last_apply_res then
return t.result, S.last_apply_res, "dup"
end
local parsed, perr = vkboxlite.parse_config_apply(payload)



payload = nil
if holder then holder.payload = nil end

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



appliedVersion = tonumber(b.appliedVersion) or 0,



actualRevision = actual_rev(b),
generation = tonumber(b.generation) or 0,
}))
end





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


end
end

local function open_session(b)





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




local seg = tostring(topic):match("([^/]+)$") or "?"
local body = payload:match('"payload":(.*)$') or payload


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


if S.pending_result then
publish(S.cli, S.pending_result[1], S.pending_result[2])
S.pending_result = nil
end
publish(S.cli, t.request, M.report_frame(b))
S.need_report = false



if not S.receipt_asked then
S.receipt_asked = true
publish(S.cli, t.request, vkboxlite.frame_receipt_query({
bindingId = b.bindingId, credentialVersion = b.credVer or 1,
}))
end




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

return true
end
elseif S.need_report and S.cli then
publish(S.cli, t.request, M.report_frame(b))
S.need_report = false
else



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





if S.apply_tried then
S.apply_tried = false
local okc, cfgstore = pcall(require, "cfg")
if okc and cfgstore and cfgstore.drop_cache then pcall(cfgstore.drop_cache) end
collectgarbage("collect")
log.info("vkboxlite", "apply 后回收: lua="
.. tostring(math.floor(collectgarbage("count"))) .. "K")
end
if not S.want then break end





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


function M.request_report() S.need_report = true end

function M.kick()
S.backoff = 1
destroy()
local sys = dep("sys", "sys")
if sys and sys.publish then pcall(sys.publish, "vkboxlite_rx") end
end





function M.publish_raw(topic, payload)
if not S.cli or not S.connected then return false, "not connected" end
return publish(S.cli, topic, payload)
end















function M.build_self_test(b, n)
n = tonumber(n) or 60
if n < 1 or n > 128 then return nil, "bad count" end
local slave = tonumber(b.slave) or 1
local nodeSn = tostring(b.nodeSn or (b.nodeKey or "node"))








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
















function M.self_test(n)
local b = M.load_binding()
if not b or not b.bindingId then return false, "unbound" end
local t = topics(b)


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

local ot, op, action = M.on_frame(t.cmd, body)


if action ~= "apply" and action ~= "dup" then
return false, "on_frame 没受理: " .. tostring(action)
end
local used1 = 0
if type(mi.meminfo) == "function" then
local okm, _, u = pcall(mi.meminfo, "lua")
if okm and type(u) == "number" then used1 = u end
end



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










local REG = { rev = nil, envelope = nil }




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






function M.node_register_ready() return REG.envelope ~= nil end
function M.node_register_rows() return REG.rows_n or 0 end





function M.invalidate_node_register()
REG.envelope, REG.rows_n, REG.rev, REG.issued = nil, 0, nil, nil
end





function M.publish_node_register(rows, revision)
local b = M.load_binding()
if not b or not b.bindingId then return false, "unbound" end
if not REG.envelope then
if not rows or #rows == 0 then return false, "还没有备好的注册报文" end
local ok, err = M.prepare_node_register(rows, revision)
if not ok then return false, err end
end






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
