





























local util = require "util"
local log = util.log()
local rtos = util.try("rtos")
local json = util.try("json")

local M = {}

local function j(t)
if not json then return "{}" end
local ok, s = pcall(json.encode, t)
if ok and type(s) == "string" then return s end
return "{}"
end








local STEPS = {
32768, 24576, 20480, 16384, 14336, 12288, 11264, 10240, 9216,
8192, 7168, 6144, 5120, 4096, 3072, 2048, 1024,
}

local function max_block()
local last_ok, first_fail = 0, 0
for i = 1, #STEPS do
local n = STEPS[i]
collectgarbage("collect")
local ok, s = pcall(string.rep, "x", n)
if ok and type(s) == "string" and #s == n then
last_ok = n
s = nil
collectgarbage("collect")
break
else
first_fail = n
end
end
return last_ok, first_fail
end



function M.mem(tag)
local p = {}
local okc, ctrl = pcall(require, "bus/ctrl")
local mode = "?"
if okc and ctrl and type(ctrl.get_mode) == "function" then
mode = tostring(ctrl.get_mode())
end
p[#p + 1] = "mode:" .. mode
p[#p + 1] = string.format("lua:%dK", math.floor(collectgarbage("count")))
if rtos then
for _, k in ipairs({ "lua", "sys" }) do
local ok, total, used = pcall(rtos.meminfo, k)
if ok and type(total) == "number" and type(used) == "number" then
if k == "sys" then
p[#p + 1] = string.format("%s:%d/%dK", k,
math.floor(used / 1024), math.floor(total / 1024))
else
p[#p + 1] = string.format("%s:%d/%d", k, used, total)
end
end
end
end
local last_ok, first_fail = max_block()
p[#p + 1] = string.format("max:%d fail:%d", last_ok, first_fail)
return "RET:MEM=" .. table.concat(p, " ") .. (tag and (" tag:" .. tostring(tag)) or "")
end



function M.reserve(n)
local okl, lk = pcall(require, "iot/vkboxlite_link")
if not okl or not lk or type(lk.reserve_cmd) ~= "function" then
return "RET:RESERVE=FAIL:no link"
end
return lk.reserve_cmd(n)
end





function M.stat()
local parts = {}
local okc, ctrl = pcall(require, "bus/ctrl")
if okc and ctrl and type(ctrl.status) == "function" then
local ok, m = pcall(ctrl.status)
if ok and m then parts[#parts + 1] = '"mode":' .. j(m) end
end
local okd, collector = pcall(require, "data/collector")
if okd and collector and type(collector.stats) == "function" then
local ok, d = pcall(collector.stats)
if ok and d then parts[#parts + 1] = '"data":' .. j(d) end
end
local okg, guard = pcall(require, "svc/guard")
if okg and guard and type(guard.status) == "function" then
local ok, g = pcall(guard.status)
if ok and g then parts[#parts + 1] = '"guard":' .. j(g) end
end
local oki, iot = pcall(require, "iot/iot")
if oki and iot and type(iot.status) == "function" then
local ok, it = pcall(iot.status)
if ok and it then parts[#parts + 1] = '"mqtt":' .. j(it) end
end
return "RET:STAT={" .. table.concat(parts, ",") .. "}"
end


function M.bind()
local okl, lk = pcall(require, "iot/vkboxlite_link")
if not okl or not lk or type(lk.status) ~= "function" then
return "RET:FAIL:BIND:no module"
end
local ok, st = pcall(lk.status)
if not ok then return "RET:FAIL:BIND:" .. tostring(st) end
return "RET:BIND=" .. j(st)
end




function M.clr_pull()
local okc, cfgstore = pcall(require, "cfg")
if not okc or not cfgstore or type(cfgstore.clear_pull) ~= "function" then
return "RET:FAIL:CLRPULL:cfgstore 不可用"
end
local ok, err, wrote = pcall(cfgstore.clear_pull)
if not ok then return "RET:FAIL:CLRPULL:" .. tostring(err) end
if not err then return "RET:FAIL:CLRPULL:" .. tostring(wrote) end
return "RET:CLRPULL=OK;cleared:" .. (wrote and "platform 配置" or "")
end

function M.handle(line)
if line == "R:MEM" then return true, M.mem() end
if line == "R:STAT" then return true, M.stat() end
if line == "R:BIND" then return true, M.bind() end
if line == "W:CLRPULL" then return true, M.clr_pull() end
local n = line:match("^W:RESERVE=(%d*)$")
if n then return true, M.reserve(tonumber(n) or 0) end
return false, nil
end

return M
