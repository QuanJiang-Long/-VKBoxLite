





























local M = {}

local byte = string.byte
local sfind = string.find
local ssub = string.sub
local concat = table.concat
local format = string.format





local ESC = {
[34] = '\\"', [92] = "\\\\", [8] = "\\b", [12] = "\\f",
[10] = "\\n", [13] = "\\r", [9] = "\\t",
}


function M.jstr(s)
if s == nil then return "null" end
s = tostring(s)
if not sfind(s, '[%c"\\]') then return '"' .. s .. '"' end
return '"' .. s:gsub('[%c"\\]', function(c)
return ESC[byte(c)] or format("\\u%04x", byte(c))
end) .. '"'
end


function M.jnum(v)
local t = type(v)
if t == "number" then
if v ~= v or v == math.huge or v == -math.huge then return "null" end
if v == math.floor(v) and v > -1e15 and v < 1e15 then
return format("%d", v)
end
return tostring(v)
end
if t == "boolean" then return v and "true" or "false" end
if t == "string" then return M.jstr(v) end
return "null"
end










local _seq = 0
function M.req_id(prefix, now)
_seq = (_seq + 1) % 65536
local p = (tostring(prefix or "rq"):gsub("[^%w_%-]", "-"))
return format("%s-%x-%04x", p, math.floor(now or os.time()), _seq)
end


local MB2DT = {
ushort = "uint16", short = "int16",
uint = "uint32", uint32 = "uint32",
int = "int32", int32 = "int32",
float = "float32", float32 = "float32",
double = "float64", float64 = "float64",
ulong = "uint64", uint64 = "uint64",
long = "int64", int64 = "int64",
}
local DT2MB = {
uint16 = "ushort", int16 = "short",
uint32 = "uint", int32 = "int",
float32 = "float", float64 = "double",
uint64 = "ulong", int64 = "long",
}
M.MB2DT, M.DT2MB = MB2DT, DT2MB

local PARITY = {
N = 0, E = 1, O = 2,
none = 0, even = 1, odd = 2, mark = 2, space = 0,
["0"] = 0, ["1"] = 1, ["2"] = 2,
}







function M.find_array(s, key)
local k = sfind(s, '"' .. key .. '"', 1, true)
if not k then return nil end
local lb = sfind(s, "[", k, true)
if not lb then return nil end
local i, depth, inq, escp = lb, 0, false, false
local n = #s
while i <= n do
local c = byte(s, i)
if inq then
if escp then escp = false
elseif c == 92 then escp = true
elseif c == 34 then inq = false end
else
if c == 34 then inq = true
elseif c == 91 then depth = depth + 1
elseif c == 93 then
depth = depth - 1
if depth == 0 then return lb + 1, i - 1 end
end
end
i = i + 1
end
return nil
end


function M.objects(s, a, b)
local i, depth, start, inq, escp = a, 0, nil, false, false
return function()
while i <= b do
local c = byte(s, i)
if inq then
if escp then escp = false
elseif c == 92 then escp = true
elseif c == 34 then inq = false end
else
if c == 34 then
inq = true
elseif c == 123 then
if depth == 0 then start = i end
depth = depth + 1
elseif c == 125 then
depth = depth - 1
if depth == 0 and start then
local obj = ssub(s, start, i)
start = nil
i = i + 1
return obj
end
end
end
i = i + 1
end
end
end


local function gstr(o, k)
return o:match('"' .. k .. '"%s*:%s*"([^"]*)"')
end
local function gnum(o, k)
return tonumber(o:match('"' .. k .. '"%s*:%s*(-?%d+%.?%d*)'))
end
local function gbool(o, k)
local t = o:match('"' .. k .. '"%s*:%s*(%a+)')
if t == "true" then return true end
if t == "false" then return false end
return nil
end


local function gobj(o, k)
local i = sfind(o, '"' .. k .. '"', 1, true)
if not i then return nil end
local lb = sfind(o, "{", i, true)
if not lb then return nil end
local depth = 0
for j = lb, #o do
local c = byte(o, j)
if c == 123 then
depth = depth + 1
elseif c == 125 then
depth = depth - 1
if depth == 0 then return ssub(o, lb, j) end
end
end
return nil
end





local rowf
function M.set_row(fn) rowf = fn end

local function mkrow(addr, count, dtype, name)
if rowf then return rowf(addr, count, dtype, name, name) end
return { addr = addr, count = count, dtype = dtype, name = name, alias = name }
end


local function safe_name(nm, id, addr)
if type(nm) == "string" and #nm >= 1 and #nm <= 16 and nm:find("^%w+$") then
return nm
end
if type(id) == "string" and #id >= 1 and #id <= 16 and id:find("^%w+$") then
return id
end
return "reg" .. tostring(addr or 0)
end










function M.parse_config_apply(body)
if type(body) ~= "string" or #body < 2 then return nil, "empty body" end

local out = {
targetVersion = tonumber(body:match('"targetVersion"%s*:%s*(%d+)')) or 0,
baseRevision = tonumber(body:match('"baseRevision"%s*:%s*(%d+)')) or 0,
takeover = (body:match('"takeover"%s*:%s*(%a+)') == "true"),
targeted = (body:match('"targeted"%s*:%s*(%a+)') == "true"),
scope = {},
devices = {},
props = {},
props_n = 0,
}


local sa, sb = M.find_array(body, "scope")
if sa then
for v in body:sub(sa, sb):gmatch('"([^"]*)"') do out.scope[#out.scope + 1] = v end
end


local ca, cb = M.find_array(body, "commInterfaces")
if ca then
for obj in M.objects(body, ca, cb) do
local pa = gobj(obj, "param") or ""
local en = gbool(obj, "enable")
if en == nil then en = (gnum(obj, "enabled") == 1) end
out.comm = {
name = gstr(obj, "name") or gstr(obj, "interfaceName"),
type = gstr(obj, "type") or gstr(obj, "interfaceType"),
enable = en,
port = gstr(pa, "portName") or gstr(pa, "serialPort"),
baud = gnum(pa, "baudRate"),
databits = gnum(pa, "dataBits"),
stopbits = gnum(pa, "stopBits"),
parity = PARITY[gstr(pa, "parity") or ""],
unitId = gnum(pa, "unitId"),
timeout = gnum(pa, "timeout"),
}
break
end
end


local coa, cob = M.find_array(body, "collInterfaces")
if coa then
for obj in M.objects(body, coa, cob) do
out.poll = { period = gnum(obj, "pollPeriod"), offline = gnum(obj, "offlinePeriod") }
break
end
end


local da, db = M.find_array(body, "devices")
if da then
for obj in M.objects(body, da, db) do
out.devices[#out.devices + 1] = {
name = gstr(obj, "name"),
protocol = gstr(obj, "protocol"),
comm = gstr(obj, "comm"),
addr = gstr(obj, "addr"),
tslName = gstr(obj, "tslName"),
pollPeriod = gnum(obj, "pollPeriod"),
}
end
end


local pa, pb = M.find_array(body, "properties")
if not pa then pa, pb = M.find_array(body, "deviceTSL") end
if pa then
local slave0 = out.comm and out.comm.unitId or 1
for obj in M.objects(body, pa, pb) do
local mb = gobj(obj, "modbus") or ""
local addr = tonumber(mb:match('"address"%s*:%s*(%d+)'))
if addr then
local qty = tonumber(mb:match('"quantity"%s*:%s*(%d+)')) or 1
local mbt = mb:match('"dataType"%s*:%s*"([%w_]+)"')
local dtype = MB2DT[mbt] or "uint16"
local id = gstr(obj, "id")
local nm = safe_name(gstr(obj, "name"), id, addr)
out.props[#out.props + 1] = mkrow(addr, qty, dtype, nm)
out.props_n = out.props_n + 1
end
end

if not out.comm then out.comm = {} end
if not out.comm.unitId then
out.comm.unitId = tonumber(out.devices[1] and out.devices[1].addr) or slave0
end
end

if out.props_n == 0 then return out, "no properties" end
return out
end



function M.to_poll(p, base)
base = base or {}
local c = p.comm or {}
local d = p.devices and p.devices[1]
local period = (p.poll and p.poll.period) or (d and d.pollPeriod)
return {
baud = c.baud or base.baud,
databits = c.databits or base.databits,
stopbits = c.stopbits or base.stopbits,
parity = c.parity or base.parity,
slave = tonumber(d and d.addr) or c.unitId or base.slave,
interval_ms = period and (period * 1000) or base.interval_ms,
timeout_ms = base.timeout_ms,
regs = p.props,
}
end





local BASE = "$vkbox/v1/b/"


function M.topic(bindingId, ver, kind, extra)
local t = BASE .. tostring(bindingId) .. "/c/" .. tostring(ver) .. "/" .. kind
if extra then return t .. "/" .. extra end
return t
end






function M.envelope(op, ctx, payload)
local now = math.floor(ctx.now or os.time())
local ttl = ctx.ttl or 300
return concat({
'{"protocolVersion":1,"requestId":', M.jstr(ctx.reqId or M.req_id(op, now)),
',"bindingId":', M.jstr(ctx.bindingId),
',"credentialVersion":', format("%d", ctx.credentialVersion or 1),
',"operation":', M.jstr(op),
',"issuedAt":', format("%d", now),
',"expiresAt":', format("%d", now + ttl),
',"payload":', payload or "{}", "}",
})
end














function M.payload_config_report(r)
r = r or {}
return concat({
'{"preconfigurationSupported":true',
',"actualRevision":', format("%d", r.actualRevision or 0),
',"appliedVersion":', format("%d", r.appliedVersion or 0),
',"resources":[]',
',"generation":', format("%d", r.generation or 0),
"}",
})
end




function M.frame_receipt_query(ctx, now)
local n = math.floor(now or os.time())
return concat({
'{"protocolVersion":1,"requestId":', M.jstr(ctx.reqId or M.req_id("rq-receipt", n)),
',"bindingId":', M.jstr(ctx.bindingId),
',"credentialVersion":', format("%d", ctx.credentialVersion or 1),
',"operation":"receipt.query"',
',"issuedAt":', format("%d", n),
',"expiresAt":', format("%d", n + 300),
',"payload":{}}',
})
end









function M.frame_node_register(op, ctx, node)
local rows = node.rows or {}
local rev = node.revision or ""
local slave = node.slaveAddr or 1
local now = math.floor(ctx.now or os.time())
local ttl = ctx.ttl or 300
local p = {
'{"protocolVersion":1,"requestId":', M.jstr(ctx.reqId or M.req_id(op, now)),
',"bindingId":', M.jstr(ctx.bindingId),
',"credentialVersion":', format("%d", ctx.credentialVersion or 1),
',"operation":', M.jstr(op),
',"issuedAt":', format("%d", now),
',"expiresAt":', format("%d", now + ttl),
',"payload":{"nodes":[{"nodeKey":', M.jstr(node.nodeKey),
',"deviceName":', M.jstr(node.deviceName or node.nodeKey),
',"endpoint":{"commName":', M.jstr(node.commName or "rtu1"),
',"slaveAddr":', M.jstr(tostring(slave)), "}",
',"source":"platform","owner":"platform","acquisition":"active"',
',"capabilities":["telemetry","write"]',
',"revision":', M.jstr(rev),
',"model":{"tslName":', M.jstr(node.tslName or node.nodeKey),
',"modelKey":', M.jstr(node.nodeKey),
',"revision":', M.jstr(rev),
',"properties":[',
}
for i = 1, #rows do
local r = rows[i]
local mbdt = DT2MB[r.dtype] or "ushort"
if i > 1 then p[#p + 1] = "," end
p[#p + 1] = '{"id":'
p[#p + 1] = M.jstr(r.name)
p[#p + 1] = ',"name":'
p[#p + 1] = M.jstr(r.name)
p[#p + 1] = ',"dataType":'
p[#p + 1] = M.jstr(mbdt)
p[#p + 1] = ',"modbus":{"slave":'
p[#p + 1] = format("%d", slave)
p[#p + 1] = ',"address":'
p[#p + 1] = format("%d", r.addr)
p[#p + 1] = ',"quantity":'
p[#p + 1] = format("%d", r.count or 1)
p[#p + 1] = ',"functionCode":3,"dataType":'
p[#p + 1] = M.jstr(mbdt)
p[#p + 1] = "}}"
end
p[#p + 1] = "]}}]}}"
return concat(p)
end


function M.payload_node_register(node)
local rows = node.rows or {}
local rev = node.revision or ""
local slave = node.slaveAddr or 1
local p = {
'{"nodes":[{"nodeKey":', M.jstr(node.nodeKey),
',"deviceName":', M.jstr(node.deviceName or node.nodeKey),
',"endpoint":{"commName":', M.jstr(node.commName or "rtu1"),
',"slaveAddr":', M.jstr(tostring(slave)), "}",
',"source":"platform","owner":"platform","acquisition":"active"',
',"capabilities":["telemetry","write"]',
',"revision":', M.jstr(rev),
',"model":{"tslName":', M.jstr(node.tslName or node.nodeKey),
',"modelKey":', M.jstr(node.nodeKey),
',"revision":', M.jstr(rev),
',"properties":[',
}
for i = 1, #rows do
local r = rows[i]
local mbdt = DT2MB[r.dtype] or "ushort"
if i > 1 then p[#p + 1] = "," end
p[#p + 1] = '{"id":'
p[#p + 1] = M.jstr(r.name)
p[#p + 1] = ',"name":'
p[#p + 1] = M.jstr(r.name)
p[#p + 1] = ',"dataType":'
p[#p + 1] = M.jstr(mbdt)
p[#p + 1] = ',"modbus":{"slave":'
p[#p + 1] = format("%d", slave)
p[#p + 1] = ',"address":'
p[#p + 1] = format("%d", r.addr)
p[#p + 1] = ',"quantity":'
p[#p + 1] = format("%d", r.count or 1)
p[#p + 1] = ',"functionCode":3,"dataType":'
p[#p + 1] = M.jstr(mbdt)
p[#p + 1] = "}}"
end
p[#p + 1] = "]}}]}"
return concat(p)
end


function M.telemetry(ctx, nodeKey, items)
local now = math.floor(ctx.now or os.time())
local p = {
'{"protocolVersion":1,"bindingId":', M.jstr(ctx.bindingId),
',"messageId":', M.jstr(ctx.messageId or M.req_id("msg", now)),
',"nodeKey":', M.jstr(nodeKey),
',"items":[',
}
for i = 1, #items do
local it = items[i]
if i > 1 then p[#p + 1] = "," end
p[#p + 1] = '{"id":'
p[#p + 1] = M.jstr(it.id)
p[#p + 1] = ',"value":'
p[#p + 1] = M.jnum(it.value)
p[#p + 1] = ',"sampledAt":'
p[#p + 1] = format("%d", it.sampledAt or now * 1000)
p[#p + 1] = ',"quality":"good"}'
end
p[#p + 1] = "]}"
return concat(p)
end






function M.result(ctx, r)
r = r or {}
local gen = ""
if r.generation ~= nil then
gen = ',"generation":' .. format("%d", tonumber(r.generation) or 0)
end
return concat({
'{"protocolVersion":1,"requestId":', M.jstr(ctx.requestId),
',"bindingId":', M.jstr(ctx.bindingId),
',"credentialVersion":', format("%d", ctx.credentialVersion or 1),
',"operation":', M.jstr(ctx.operation or "config.apply"),
',"status":', M.jstr(r.status or "applied"),
',"code":', M.jstr(r.code or "OK"),
',"appliedVersion":', format("%d", r.appliedVersion or 0),
',"actualRevision":', format("%d", r.actualRevision or 0),
gen,
',"payload":{"outcome":', M.jstr(r.outcome or r.status or "applied"),
',"failureDetail":', M.jstr(r.detail or ""),
(r.generation ~= nil and (',"generation":' .. format("%d", tonumber(r.generation) or 0)) or ""),
"}}",
})
end













local HEXD = "0123456789abcdef"

local function to_hex8(n)
n = math.floor(n) % 4294967296
local s = ""
for _ = 1, 8 do
local d = n % 16
s = string.sub(HEXD, d + 1, d + 1) .. s
n = math.floor(n / 16)
end
return s
end

function M.revision(rows)
local h = 2166136261
for i = 1, #rows do
local r = rows[i]
local s = tostring(r.addr) .. ":" .. tostring(r.count) .. ":" .. tostring(r.dtype) .. ":" .. tostring(r.name)
for j = 1, #s do
h = (h * 131 + byte(s, j)) % 4294967291
end
end
return to_hex8(h)
end

return M
