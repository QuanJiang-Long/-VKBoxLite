
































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





function M.mode()
local okc, ctrl = pcall(require, "bus/ctrl")
if not okc or not ctrl or type(ctrl.status) ~= "function" then
return "RET:FAIL:MODE:no ctrl"
end
local ok, m = pcall(ctrl.status)
if not ok or not m then return "RET:FAIL:MODE:" .. tostring(m) end
return "RET:MODE=" .. j(m)
end



function M.pullcfg()
local oki, iot = pcall(require, "iot/iot")
if not oki or not iot or type(iot.pull_start) ~= "function" then
return "RET:FAIL:PULLCFG:iot 不可用"
end
if type(iot.pulling) == "function" and iot.pulling() then
return "RET:PULLCFG=BUSY"
end
local ok, err = iot.pull_start()
if not ok then return "RET:FAIL:PULLCFG:" .. tostring(err) end
return "RET:PULLCFG=started"
end

function M.pullstat()
local oki, iot = pcall(require, "iot/iot")
if not oki or not iot or type(iot.pull_status) ~= "function" then
return "RET:FAIL:PULLCFG:iot 不可用"
end
local ok, st = pcall(iot.pull_status)
if not ok or not st then return "RET:FAIL:PULLCFG:" .. tostring(st) end
return "RET:PULLCFG=" .. j(st)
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



local pok, r1, r2, r3 = pcall(cfgstore.clear_pull)
if not pok then return "RET:FAIL:CLRPULL:" .. tostring(r1) end
if not r1 then return "RET:FAIL:CLRPULL:" .. tostring(r2) end
return "RET:CLRPULL=OK;cleared:" .. (r3 and "platform 配置" or "(本来就是空的)")
end









function M.set_cfg(payload)
if not json then return "RET:FAIL:CFG:json 不可用" end
local ok, t = pcall(json.decode, payload)
if not ok or type(t) ~= "table" then return "RET:FAIL:CFG:bad json" end
local okc, cfgstore = pcall(require, "cfg")
if not okc or not cfgstore or type(cfgstore.save_poll_norm) ~= "function" then
return "RET:FAIL:CFG:cfgstore 不可用"
end
local n, err = cfgstore.normalize_poll(t, true)
if not n then return "RET:FAIL:CFG:" .. tostring(err) end




M.make_room()
local pok, a1, a2 = pcall(cfgstore.save_poll_norm, n)
if not pok then return "RET:FAIL:CFG:" .. tostring(a1) end
if not a1 then return "RET:FAIL:CFG:" .. tostring(a2) end


if cfgstore.drop_cache then pcall(cfgstore.drop_cache) end
M.make_room()





local okr, ap = pcall(require, "svc/apply")
if okr and ap and ap.arm_reboot and ap.reboot_now then
pcall(ap.arm_reboot)
local sys = util.try("sys")
if sys and sys.taskInit then
sys.taskInit(function()
if sys.wait then sys.wait(1500) end
ap.reboot_now("手动 W:CFG 保存(轻量层)")
end)
end
end
return string.format("RET:CFG=OK;regs:%d", #((n.regs) or {}))
end





function M.make_room()
collectgarbage("collect")
collectgarbage("collect")
local okc, cfgstore = pcall(require, "cfg")
if okc and cfgstore and cfgstore.drop_cache then pcall(cfgstore.drop_cache) end
local okd, collector = pcall(require, "data/collector")
if okd and collector and collector.clear_all then pcall(collector.clear_all) end
local okp, poll = pcall(require, "bus/poll")
if okp and poll and poll.is_running and poll.is_running() then pcall(poll.stop) end
collectgarbage("collect")
end















function M.get_bootmode()
local okc, cfgstore = pcall(require, "cfg")
if not okc or not cfgstore or type(cfgstore.load_sys) ~= "function" then
return "RET:FAIL:BOOTMODE:cfgstore 不可用"
end
local sysc = cfgstore.load_sys()
return "RET:BOOTMODE=" .. tostring(sysc and sysc.boot_mode or "idle")
end

function M.set_bootmode(arg)
local okc, cfgstore = pcall(require, "cfg")
if not okc or not cfgstore or type(cfgstore.set_boot_mode) ~= "function" then
return "RET:FAIL:BOOTMODE:cfgstore 不可用"
end

local pok, ok1, err1, cleared = pcall(cfgstore.set_boot_mode, arg)
if not pok then return "RET:FAIL:BOOTMODE:" .. tostring(ok1) end
if not ok1 then return "RET:FAIL:BOOTMODE:" .. tostring(err1) end
if type(cleared) == "table" and #cleared > 0 then
return "RET:BOOTMODE=OK;cleared:" .. table.concat(cleared, "+")
end
return "RET:BOOTMODE=OK"
end

function M.set_mode(arg)
local okc, ctrl = pcall(require, "bus/ctrl")
if not okc or not ctrl or type(ctrl.switch_mode) ~= "function" then
return "RET:FAIL:MODE:ctrl 不可用"
end
local v = tostring(arg or ""):gsub("^%s+", ""):gsub("%s+$", ""):lower()
if v == "stop" then v = "idle" end


local pok, ok1, msg, cleared, notcleared = pcall(ctrl.switch_mode, v)
if not pok then return "RET:FAIL:MODE:" .. tostring(ok1) end
if not ok1 then return "RET:FAIL:MODE:" .. tostring(msg) end


local segs = {}
local buckets = { { "cleared", cleared }, { "notcleared", notcleared } }
for i = 1, 2 do
local key, list = buckets[i][1], buckets[i][2]
if type(list) == "table" and #list > 0 then
local parts = {}
for j = 1, #list do parts[j] = tostring(list[j]):gsub(";", " ") end
segs[#segs + 1] = key .. ":" .. table.concat(parts, "+")
end
end
if #segs == 0 then return "RET:MODE=OK" end
return "RET:MODE=OK;" .. table.concat(segs, ";")
end

function M.handle(line)
if line == "R:MEM" then return true, M.mem() end
if line == "R:STAT" then return true, M.stat() end
if line == "R:MODE" then return true, M.mode() end
if line == "R:PULLCFG" then return true, M.pullstat() end
if line == "W:PULLCFG" then return true, M.pullcfg() end
if line == "R:BIND" then return true, M.bind() end
if line == "R:BOOTMODE" then return true, M.get_bootmode() end
if line == "W:CLRPULL" then return true, M.clr_pull() end
local cfg = line:match("^W:CFG=(.*)$")
if cfg then return true, M.set_cfg(cfg) end
local bm = line:match("^W:BOOTMODE=(.*)$")
if bm then return true, M.set_bootmode(bm) end
local md = line:match("^W:MODE=(.*)$")
if md then return true, M.set_mode(md) end
local n = line:match("^W:RESERVE=(%d*)$")
if n then return true, M.reserve(tonumber(n) or 0) end
return false, nil
end

return M
