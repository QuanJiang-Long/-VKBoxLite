

























local util = require "util"
local log = util.log()
local rtos = util.try("rtos")
local fskv = util.try("fskv")
local cfgstore = require "cfg"
local ctrl = require "bus/ctrl"


local iot = util.try("iot/iot")

local M = {}

local SLOT_POLL, SLOT_PULL = "poll", "pull"




















local want_reboot = false

function M.arm_reboot() want_reboot = true end
function M.reboot_armed() return want_reboot end
function M.clear_reboot() want_reboot = false end

function M.reboot_now(why)
want_reboot = false
local mode = ctrl.get_mode()
if mode == "manual" or mode == "platform" or mode == "sniff" or mode == "idle" then
local ok, err = pcall(cfgstore.save_sys, { boot_mode = mode })
if not ok or err == false then
log.warn("apply", "软重启前写 boot_mode 失败:", tostring(err))
end
end
if fskv and fskv.save then pcall(fskv.save) end
log.info("apply", "保存后软重启: boot_mode 跟随=" .. tostring(mode) .. " 原因=" .. tostring(why or ""))
if rtos and rtos.reboot then
pcall(rtos.reboot)
else
log.warn("apply", "rtos.reboot 不可用, 跳过软重启")
end
end


local function lua_free()
if not rtos then return nil end
local ok, total, used = pcall(rtos.meminfo, "lua")
if ok and type(total) == "number" and type(used) == "number" then
return total - used
end
return nil
end
M.lua_free = lua_free





local poll_mod
local poll_tried = false
local function pollmod(load)
if load then
if not poll_tried then
poll_tried = true
local ok, p = pcall(require, "bus/poll")
poll_mod = ok and p or nil
if not poll_mod then log.warn("apply", "bus/poll 加载失败") end
end
return poll_mod
end
if not poll_tried then return nil end
return poll_mod
end
M.pollmod = pollmod

function M.poll_loaded()
return poll_mod ~= nil
end





local TR_ON, TR, TR_LAST = false, nil, nil

local function trc_sample(stage)
if not TR then return end
local used, mx = -1, -1
if rtos then
local ok, _, u, m = pcall(rtos.meminfo, "lua")
if ok then
if type(u) == "number" then used = u end
if type(m) == "number" then mx = m end
end
end
local s = TR.s
s[#s + 1] = string.format("%s %d/%d", stage, used, mx)
end
M.trc_sample = trc_sample

function M.trc_on(on)
TR_ON = on and true or false
end

local function trc_begin(nbytes)
if not TR_ON then return end


if TR then TR_LAST = TR end
TR = { arg = nbytes, regs = -1, tot = -1, s = {} }
if rtos then
local ok, t = pcall(rtos.meminfo, "lua")
if ok and type(t) == "number" then TR.tot = t end
end
trc_sample("enter")
end
M.trc_begin = trc_begin


local function trc_freed()
if not TR then return end
collectgarbage("collect")
trc_sample("freed")
end
M.trc_freed = trc_freed

local function trc_regs(n)
if not TR then return end
TR.regs = (type(n) == "table") and #(n.regs or {}) or -1
end
M.trc_regs = trc_regs


local function trc_line(tr, tag)
if not tr then return nil end
local p = { string.format("%s arg=%d regs=%d tot=%d", tag, tr.arg, tr.regs, tr.tot) }
for i = 1, #tr.s do p[#p + 1] = tr.s[i] end
return table.concat(p, " | ")
end
M.trc_line = trc_line


function M.trc_pick()
return TR, TR_LAST
end








function M.commit(t)





local n, err = cfgstore.normalize_poll(t, true)

trc_sample("norm")


if not n then return false, tostring(err) end
trc_regs(n)
trc_freed()
local cur_mode = ctrl.get_mode()
local slot = (cur_mode == "platform") and SLOT_PULL or SLOT_POLL
local ok, serr





local saver = (slot == SLOT_PULL) and cfgstore.save_pull_norm or cfgstore.save_poll_norm
local pok, a1, a2 = pcall(saver, n)
if pok then
ok, serr = a1, a2
else
ok, serr = false, "保存路径异常@" .. tostring(cfgstore.stage or "?") .. ": " .. tostring(a1)
end

trc_sample("saved")
if not ok then return false, tostring(serr or "写入失败") end









if cfgstore.drop_cache then pcall(cfgstore.drop_cache) end





local in_poll_mode = cur_mode == "manual" or cur_mode == "platform"

local poll = pollmod(true)
if not poll then return false, "bus/poll 不可用" end
if poll.needs_restart(n) then
if poll.is_running() then
poll.stop()
poll.apply_cfg(n)


poll.start(slot, n)
else
poll.apply_cfg(n)
if in_poll_mode then poll.start(slot, n) end
end
else
poll.apply_cfg(n)
if in_poll_mode and not poll.is_running() then




poll.start(slot, n)
end
end
if iot and iot.reply_config then pcall(iot.reply_config) end

trc_sample("done")




want_reboot = true
return true
end

return M
