local util = require "util"
local log = util.log()
local sys = util.try("sys")





local mon_mod
local mon_tried = false
local function monmod(load)
if load then
if not mon_tried then
mon_tried = true
local ok, m = pcall(require, "bus/mon")
mon_mod = ok and m or nil
if not mon_mod then log.warn("ctrl", "bus/mon 加载失败") end
end
return mon_mod
end
if not mon_tried then return nil end    -- 从没加载 => 一定没在跑
return mon_mod
end


local EMPTY_MON = {
running = false, detecting = false, detected = nil, gen = 0, baud = 9600,
frames = 0, rsps = 0, reqs = 0, pending = 0, last_rx = 0, buf = 0,
rx_bytes = 0, errs = 0, alloc_err = 0, orphans = 0, paired = 0,
hist_aliases = 0, infer_rows = 0, infer_view_n = 32, infer_view_off = 0,
infer_clamped = 0, detect_round = 0, detect_fail = 0,
}

local cfgstore = require "cfg"
local mqttcfg = require "iot/mqttcfg"
local iot = util.try("iot/iot")

local M = {}









local poll_mod
local poll_tried = false
local function pollmod(load)
if load then
if not poll_tried then
poll_tried = true
local ok, p = pcall(require, "bus/poll")
poll_mod = ok and p or nil
if not poll_mod then log.warn("ctrl", "bus/poll 加载失败") end
end
return poll_mod
end
if not poll_tried then return nil end   -- 从没加载 => 一定没在跑
return poll_mod
end


local EMPTY_POLL = { running = false, timeout_ms = 500, baud = 9600, slave = 1,
interval = 5000, timeout = 0, regs = 0, gen = 0, zero = 0,
ok = 0, rounds = 0, werr = 0 }
local EMPTY_WRITE = { done = 0, queued = 0, fail = 0, qmax = 8 }






local S = { cur = "idle" }

local SWITCH_DELAY_MS = 50










local SLOT_POLL, SLOT_PULL = "poll", "pull"
local SLOT = { manual = SLOT_POLL, platform = SLOT_PULL }




local function switch_delay()
if not sys then return end
local ok = pcall(sys.wait, SWITCH_DELAY_MS)
if ok then return end
pcall(sys.taskInit, function()
pcall(sys.wait, SWITCH_DELAY_MS)
end)
end






local function stop_sniff()
local mon = monmod(false)       -- 没加载过 = 没在嗅探, 不为此把 23KB 拉进来
if not (mon and mon.is_running()) then return end

local save_data = nil
if cfgstore and mon.infer then
local infer_data = mon.infer(true)  -- force=true 取最新值
local detect_result = mon.detect_result()
if infer_data and infer_data.regs and #infer_data.regs > 0 and detect_result then
save_data = {
baud = detect_result.baud,
databits = detect_result.databits or 8,
stopbits = detect_result.stopbits or 1,
parity = detect_result.parity or 0,
slave = 1,
regs = {},
}
for _, r in ipairs(infer_data.regs) do
save_data.regs[#save_data.regs + 1] = {
addr = r.addr,
count = r.count or 1,
fc = r.fc or 3,
dtype = r.dtype or "uint16",
name = r.name or "",
id = r.id or "",
}
end
end
end

if mon.stop_auto_save then mon.stop_auto_save() end
mon.stop()
if cfgstore and cfgstore.clear_alias then pcall(cfgstore.clear_alias) end

if save_data and sys then
sys.taskInit(function()
local ok, err = cfgstore.save_infer(save_data)
if ok then
log.info("ctrl", "sniff: async saved infer table, regs=" .. #save_data.regs)
else
log.warn("ctrl", "sniff: async save ds_infer failed: " .. tostring(err))
end
end)
end
end

function M.switch_mode(mode, from_boot)



from_boot = from_boot or false

local mon = monmod(false)
if type(mode) ~= "string" then
return false, "FAIL unknown mode (use manual/platform/sniff/idle)"
end
mode = mode:lower():gsub("^%s+", ""):gsub("%s+$", "")




if (mode == "manual" or mode == "platform" or mode == "sniff") and mon and mon.is_detecting() then
return false, "BUSY: 正在识别通讯参数, 完成后自动开始旁听(或先 W:MODE=idle 放弃)"
end
if mode == "manual" or mode == "platform" then










if mon and mon.is_running() then
stop_sniff()
switch_delay()
end









local pm = pollmod(false)
if pm and pm.is_running() then pm.stop() end







if cfgstore and cfgstore.drop_cache then pcall(cfgstore.drop_cache) end
do
local okc, col = pcall(require, "data/collector")
if okc and col and col.clear_all then pcall(col.clear_all) end
end
collectgarbage("collect")






local slot = SLOT[mode]



if iot then pcall(iot.set_manual, mode == "manual", mode) end








local have_cfg, why = true, nil
if mode == "manual" then
have_cfg, why = cfgstore and cfgstore.has_poll_cfg and cfgstore.has_poll_cfg()
elseif mode == "platform" then










if not pm then pm = pollmod(true) end
have_cfg, why = cfgstore and cfgstore.has_pull_cfg and cfgstore.has_pull_cfg()
end
if have_cfg then








local cfg = (slot == SLOT_PULL) and cfgstore.load_pull() or cfgstore.load_poll()
local n = nil



if not pm then pm = pollmod(true) end
if cfg and pm then n = cfgstore.normalize_poll(cfg, true) end





collectgarbage("collect")
local sok, serr = false, nil
if pm then sok, serr = pm.start(slot, n) end
if not sok then


return false, "FAIL poll start" .. (serr and (": " .. tostring(serr)) or "")
end
else




if why then
log.warn("ctrl", string.format(
"%s 档: %s 槽读不出来(%s), 本次不起轮询", mode, slot, why))
else
log.info("ctrl", string.format(
"%s 档: %s 槽空, 暂不起轮询, 等配置就位后由 W:CFG / auto_apply 补起",
mode, slot))
end
end
if mode == "platform" then





local ok, err = iot and iot.pull_start()
if not ok then



log.warn("ctrl", "platform entered but pull_start failed: " .. tostring(err))
S.cur = "platform"  -- 34-fix: 即便 pull_start 失败, 档位也切了
return true, "OK platform (拉取未启动: " .. tostring(err) .. ")"
end
S.cur = "platform"  -- 34-fix: 记下当前 mode
return true, "OK platform, pulling"
end





if iot then pcall(iot.hello) end
S.cur = "manual"  -- 34-fix: 记下当前 mode
return true, "OK manual started"

elseif mode == "sniff" then

mon = monmod(true)
if not mon then return false, "FAIL bus/mon 加载失败" end


local pm2 = pollmod(false)
if pm2 and pm2.is_running() then
pm2.stop()
switch_delay()
end
if mon.is_running() then stop_sniff() end







local infer_cfg, infer_why
if cfgstore and cfgstore.has_infer_cfg then
infer_cfg, infer_why = cfgstore.has_infer_cfg()
end
if infer_why then
log.warn("ctrl", "sniff: ds_infer 读不出来(" .. tostring(infer_why) .. "), 本轮重新识别")
end
local start_params = nil
if infer_cfg then
local c = cfgstore.load_infer()
if c and c.regs and #c.regs > 0 then
start_params = {
baud = c.baud,
databits = c.databits,
stopbits = c.stopbits,
parity = c.parity,
}
log.info("ctrl", "sniff: loaded ds_infer, skip detect, baud=" .. tostring(c.baud))
end
end




if cfgstore and cfgstore.clear_alias then pcall(cfgstore.clear_alias) end











if iot then pcall(iot.set_manual, false, "sniff") end

if mon.start(start_params) then

if mon.start_auto_save then mon.start_auto_save() end
if start_params then



local c = cfgstore.load_infer()
if c then
_G.mon_detect_result = {
baud = c.baud,
databits = c.databits or 8,
stopbits = c.stopbits or 1,
parity = c.parity or 0,
fallback = false,
}
end

if iot then pcall(iot.pull_start) end

if cfgstore and mon.load_infer then
pcall(mon.load_infer, c and c.regs or {}, c and c.slave or 1)
end
S.cur = "sniff"
return true, "OK sniff started (from persist)"
else

mon.request_detect()
if iot then pcall(iot.pull_start) end
S.cur = "sniff"
return true, "OK sniff started, detecting"
end
end
return false, "FAIL sniff start"

elseif mode == "idle" or mode == "stop" then






local pm3 = pollmod(false)
if pm3 then
pm3.stop()














local col = util.try("data/collector")
if col then col.clear_all() end
end
stop_sniff()

local cleared, notcleared = {}, {}
if not from_boot then
cleared, notcleared = M.reset_user_cfg()
log.info("ctrl", "idle: cleared " .. table.concat(cleared, "+"))


if #notcleared > 0 then
log.warn("ctrl", "idle: NOT cleared " .. table.concat(notcleared, "+"))
end
else
log.debug("ctrl", "idle(boot): preserving config")
end
S.cur = "idle"


return true, "OK idle (bus released)", cleared, notcleared

else
return false, "FAIL unknown mode (use manual/platform/sniff/idle)"
end
end










function M.reset_user_cfg()
local cleared, failed = cfgstore.reset_user()

local ok, err, wrote = mqttcfg.clear_manual()
if ok then
if wrote then cleared[#cleared + 1] = "mqtt_manual" end
else


log.warn("ctrl", "reset mqtt_manual fail:", tostring(err))
failed[#failed + 1] = "mqtt_manual:" .. tostring(err)
end

if wrote and iot then pcall(iot.kick) end
return cleared, failed
end






function M.get_mode()
return S.cur
end

function M.is_busy()
local pm = pollmod(false)
local mm = monmod(false)
return ((pm and pm.is_running()) or (mm and mm.is_running())) and true or false
end



function M.poll_loaded()
return poll_mod ~= nil
end

function M.status()
local pm = pollmod(false)
local mm = monmod(false)
return {
mode = M.get_mode(),
busy = M.is_busy(),


poll_src = (pm and pm.is_running() and pm.cur_slot()) or nil,
pull_ready = cfgstore.pull_src(),
pull = iot and iot.pull_status() or nil,
poll = pm and pm.status() or EMPTY_POLL,
mon = (mm and mm.status()) or EMPTY_MON,
write = pm and pm.write_status() or EMPTY_WRITE,
}
end

log.info("ctrl", "mode arbiter ready, default=idle")

return M
