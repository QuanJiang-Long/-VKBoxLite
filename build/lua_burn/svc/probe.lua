

















local util = require "util"
local log = util.log()
local rtos = util.try("rtos")

local M = {}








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

function M.handle(line)
if line == "R:MEM" then return true, M.mem() end
local n = line:match("^W:RESERVE=(%d*)$")
if n then return true, M.reserve(tonumber(n) or 0) end
return false, nil
end

return M
