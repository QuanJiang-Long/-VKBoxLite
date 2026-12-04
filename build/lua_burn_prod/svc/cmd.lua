local util = require "util"
local cfg = require "core/config"
local log = util.log()

local uart = util.get("uart")
local json = util.try("json")
local rtos = util.try("rtos")
local mobile = util.try("mobile")

local sn = require "sn/sn"
local ctrl = require "bus/ctrl"
local collector = require "data/collector"
local cfgstore = require "cfg"



local row_out = cfgstore.row_out or function(r) return r end
local row_norm = cfgstore.row_norm or function(r) return r end
local mqtt_cfg = require "iot/mqttcfg"
local iot = util.try("iot/iot")
local guard = util.try("svc/guard")

local M = {}



local function lua_free()
if not rtos then return nil end
local ok, total, used = pcall(rtos.meminfo, "lua")
if ok and type(total) == "number" and type(used) == "number" then
return total - used
end
return nil
end





local poll_mod
local poll_tried = false
local function pollmod(load)
if load then
if not poll_tried then
poll_tried = true
local ok, p = pcall(require, "bus/poll")
poll_mod = ok and p or nil
if not poll_mod then log.warn("cmd", "bus/poll 加载失败") end
end
return poll_mod
end
if not poll_tried then return nil end
return poll_mod
end


function M.poll_loaded()
return poll_mod ~= nil
end








local mon_mod
local mon_tried = false
local function monmod(load)
if load then
if not mon_tried then
mon_tried = true
local ok, m = pcall(require, "bus/mon")
mon_mod = ok and m or nil
if not mon_mod then log.warn("cmd", "bus/mon 加载失败") end
end
return mon_mod
end
if not mon_tried then return nil end
return mon_mod
end


function M.mon_loaded()
return mon_mod ~= nil
end




local MODE_MANUAL, MODE_PLATFORM, MODE_IDLE, MODE_SNIFF = "manual", "platform", "idle", "sniff"

local SLOT_POLL, SLOT_PULL = "poll", "pull"

local UART_ID = uart.VUART_0
if UART_ID == nil then UART_ID = 4 end

local g_cmds = {}



















local function tx_frags(frags)
local n = 0
for i = 1, #frags do n = n + #frags[i] end

local head = ""
for i = 1, #frags do
if #head >= 80 then break end
head = head .. frags[i]:sub(1, 80 - #head)
end
log.debug("cmd", "tx:", n, "B:", head)
for i = 1, #frags do
if #frags[i] > 0 then pcall(uart.write, UART_ID, frags[i]) end
end
end

function M.reply(s)
tx_frags({ s, "\r\n" })
end


local function reply_big(key, payload)
tx_frags({ key, payload, "\r\n" })
end












local function json_reply_frags(key, val)
local t
if type(val) == "table" then
t = { key, "{" }
for i = 1, #val do
if i > 1 then t[#t + 1] = "," end
t[#t + 1] = val[i]
end
t[#t + 1] = "}"
else
t = { key, val }
end
t[#t + 1] = "\r\n"
return t
end
local function json_reply_str(key, val)
return table.concat(json_reply_frags(key, val))
end
local function reply_json(key, val)
tx_frags(json_reply_frags(key, val))
end




function M._json_reply_str(key, val)
return json_reply_str(key, val)
end


local function blocked_while_detecting(cmd)

local m = monmod(false)
if not (m and m.is_detecting()) then return false end
M.reply("RET:FAIL:" .. cmd .. ":BUSY: 正在识别通讯参数, 完成后自动开始旁"
.. "听(或先 W:MODE=idle 放弃)")
return true
end

local function device_id_str()
local ok, snc = pcall(require, "sn/sn")
if ok and snc and snc.state() == "ready" then
return _G.get_device_sn and _G.get_device_sn()
end
return nil
end

function M.reg(cmd, fn) g_cmds[cmd] = fn end

local function jencode(t)
if not json then return "{}" end
local ok, s = pcall(json.encode, t)
return ok and s or "{}"
end

local function jdecode(s)
if not json then return nil end
local ok, t = pcall(json.decode, s)
return ok and t or nil
end




local function brief(v, n)
local s = tostring(v):gsub("[\r\n]", " ")
n = n or 80
if #s > n then s = s:sub(1, n) end
return s
end




local function pool_tag()
if not rtos then return "" end
local ok, total, used = pcall(rtos.meminfo, "lua")
if not ok or type(total) ~= "number" or type(used) ~= "number" then return "" end
return " pool " .. math.floor(used) .. "/" .. math.floor(total)
end










local function jencode_err(t)
if not json then return nil, "json 库不可用" end
local ok, s = pcall(json.encode, t)
if ok and type(s) == "string" then return s end
return nil, brief(s) .. pool_tag()
end




local function jdecode_err(s)
if not json then return nil, "json 库不可用" end
local ok, t = pcall(json.decode, s)
if ok and t ~= nil then return t end
return nil, brief(ok and "解码结果为空" or t) .. pool_tag()
end













local function tx_stream(tag)
local st = { buf = {}, size = 0, sent = 0 }
function st.flush()
if st.size == 0 then return end
local s = table.concat(st.buf)
st.buf, st.size = {}, 0
pcall(uart.write, UART_ID, s)
st.sent = st.sent + #s
end
function st.add(s)
st.buf[#st.buf + 1] = s
st.size = st.size + #s
if st.size >= 512 then st.flush() end
end
function st.abort(msg)
if st.sent == 0 then
st.buf, st.size = {}, 0
return false, msg
end
st.flush()
pcall(uart.write, UART_ID, "\r\n")
log.warn("cmd", tag, "发送中途失败:", brief(msg))
return true
end
return st
end









local function cfg_reply_stream(cfg, slot, src)
local st = tx_stream("R:CFG")
local add, abort = st.add, st.abort
local function enc(v, what)
local s, e = jencode_err(v)
if not s then return nil, what .. " 编码失败: " .. tostring(e) end
return s
end

add("RET:CFG={\"cfg\":{")
local first = true

local keys = {}
for k, v in pairs(cfg) do
local tv = type(v)
if k ~= "regs" and (tv == "number" or tv == "string" or tv == "boolean") then
keys[#keys + 1] = k
end
end
table.sort(keys)
for i = 1, #keys do
local k = keys[i]
local v = cfg[k]
local jv
if type(v) == "number" then
if v ~= v or v == math.huge or v == -math.huge then
return abort("字段 " .. k .. " 不是有限数")
end
jv = tostring(v)
else
local e
jv, e = enc(v, "字段 " .. k)
if not jv then return abort(e) end
end
if not first then add(",") end
add('"' .. k .. '":' .. jv)
first = false
end

if type(cfg.regs) == "table" then
if not first then add(",") end
add('"regs":[')
for i = 1, #cfg.regs do
if i > 1 then add(",") end

local s, e = enc(row_out(cfg.regs[i]), "第 " .. i .. " 行")
if not s then return abort(e) end
add(s)
end
add("]")
first = false
end
add('},"slot":')
local ss, se = enc(slot, "slot")
if not ss then return abort(se) end
add(ss)
add(',"src":')
local rs, re = enc(src, "src")
if not rs then return abort(re) end
add(rs)
add("}\r\n")
st.flush()
log.debug("cmd", "tx:", st.sent, "B:", "RET:CFG=(流式)")
return true
end




local function reply_array_stream(key, arr)
local st = tx_stream(key)
st.add(key .. "[")
if type(arr) == "table" then
for i = 1, #arr do
if i > 1 then st.add(",") end
local s, e = jencode_err(row_out(arr[i]))
if not s then return st.abort("第 " .. i .. " 行编码失败: " .. tostring(e)) end
st.add(s)
end
end
st.add("]\r\n")
st.flush()
log.debug("cmd", "tx:", st.sent, "B:", key .. "(流式)")
return true
end

local function trim(s) return (s:gsub("^%s*(.-)%s*$", "%1")) end



local function mode_seg(key, list)
if type(list) ~= "table" or #list == 0 then return nil end
local parts = {}
for i = 1, #list do
parts[i] = tostring(list[i]):gsub(";", " ")
end
return key .. ":" .. table.concat(parts, "+")
end












function M.push_infer()
local mon = monmod(false)
if not mon then return false end

local prov = package.loaded["sn/prov"]
if prov and prov.busy and prov.busy() then
log.debug("cmd", "skip INFER_PUSH: SN busy")
return false
end
local off, n = mon.infer_view()
local ok, inf = pcall(mon.infer_page, off, n)
if not ok or type(inf) ~= "table" then return false end

if iot and iot.attach_names then inf = iot.attach_names(inf) end
reply_big("RET:INFER_PUSH=", jencode(inf))
return true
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







local function trc_freed()
if not TR then return end
collectgarbage("collect")
trc_sample("freed")
end

local function trc_regs(n)
if not TR then return end
TR.regs = (type(n) == "table") and #(n.regs or {}) or -1
end




local function trc_line(tr, tag)
if not tr then return nil end
local p = { string.format("%s arg=%d regs=%d tot=%d", tag, tr.arg, tr.regs, tr.tot) }
for i = 1, #tr.s do p[#p + 1] = tr.s[i] end
return table.concat(p, " | ")
end









local function commit_config(t)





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
return true
end








local up = { on = false, n = 0, got = 0, rows = {}, bytes = 0, mode = nil }





local up_denied_at = 0
local function now_s()
local t = os and os.time and os.time()
return type(t) == "number" and t or 0
end





local function up_reset(why, keep_hold)
if up.on and up.got > 0 then
log.info("cmd", "分片暂存作废:", why or "-", "已收 " .. up.got .. "/" .. up.n)
end



local had_rows = up.on and up.got > 0
up.on, up.n, up.got, up.bytes, up.mode = false, 0, 0, 0, nil
up.rows = {}
if had_rows then collectgarbage("collect") end


if not keep_hold and iot and iot.hold then pcall(iot.hold, false) end
end













local HOLD_IDLE_S  = 60
local HOLD_TICK_MS = 5000
local hold = { armed = false, stopped = false, touched = 0, gen = 0 }




local hold_restore



local cbegin_guard





local function max_block(steps)
local last_ok, first_fail = 0, 0
for i = 1, #steps do
local n = steps[i]
collectgarbage("collect")
local ok, s = pcall(string.rep, "x", n)
if ok and type(s) == "string" and #s == n then
last_ok = n




s = nil
collectgarbage("collect")
else
first_fail = n
break
end
end
return last_ok, first_fail
end


local function lua_used()
if not rtos then return nil end
local ok, total, used = pcall(rtos.meminfo, "lua")
if ok and type(used) == "number" then return used, total end
return nil
end












local function make_room()
local did = {}
local poll = pollmod(false)
if poll and poll.is_running and poll.is_running() then


poll.stop()
hold.stopped = true
did[#did + 1] = "poll"
end
if collector.clear_all then
local n = collector.clear_all()
did[#did + 1] = "cache:" .. tostring(n or "?")
end
if cfgstore.drop_cache then
did[#did + 1] = "cfgcache:" .. tostring(cfgstore.drop_cache() or "?")
end
if iot and iot.drop_alias_cache then pcall(iot.drop_alias_cache) end
collectgarbage("collect")
collectgarbage("collect")
return did
end

local function hold_disarm()
hold.armed = false
hold.gen = hold.gen + 1     -- 让在跑的兜底协程下一轮自己退出
end



local function hold_arm()
hold.armed = true
hold.touched = os.time()
hold.gen = hold.gen + 1
local mygen = hold.gen
local sok, sys = pcall(require, "sys")
if not sok or not sys or not sys.taskInit or not sys.wait then
log.warn("cmd", "分片上传的静默兜底没装上(没有 sys 协程), 只能靠 W:CSABORT 还轮询")
return
end
sys.taskInit(function()
while hold.armed and mygen == hold.gen do
sys.wait(HOLD_TICK_MS)
if not (hold.armed and mygen == hold.gen) then break end
if os.time() - hold.touched >= HOLD_IDLE_S then
log.warn("cmd", "分片上传静默超 " .. HOLD_IDLE_S .. "s, 作废会话并交还轮询")
up_reset("静默超时")
hold_restore("静默超时")
return
end
end
end)
end


local function hold_touch()
if hold.armed then hold.touched = os.time() end
end


hold_restore = function(why)
hold_disarm()


if iot and iot.hold then pcall(iot.hold, false) end
if not hold.stopped then return end
hold.stopped = false
local m = ctrl.get_mode()

if m ~= "manual" and m ~= "platform" then
log.info("cmd", "分片上传结束(" .. tostring(why) .. "), 当前档 " .. tostring(m) .. " 不起轮询")
return
end
local poll = pollmod(false)
if not poll then
log.warn("cmd", "分片上传结束(" .. tostring(why) .. ") 但 bus/poll 不在, 轮询没还回来")
return
end
if poll.is_running() then return end   -- commit_config 已经按新配置起了
log.info("cmd", "分片上传结束(" .. tostring(why) .. "), 按 fskv 里那份旧配置恢复轮询")


local ok, err = pcall(poll.start, (m == "platform") and SLOT_PULL or SLOT_POLL)
if not ok then log.warn("cmd", "恢复轮询失败:", tostring(err)) end
end


function M._cshold_fire()
up_reset("_cshold_fire")
hold_restore("_cshold_fire")
end


local function reg_cmds()


M.reg("R:INFO", function()
local function mval(k)
if not mobile then return nil end
local v = mobile[k]
if type(v) == "function" then
local ok, r = pcall(v)
return ok and r or nil
end
return v
end
local okc, c = pcall(cfgstore.load_poll)
local pc = okc and c or nil
local okm, mc = pcall(mqtt_cfg.load)
local mq = okm and mc or nil
reply_json("RET:INFO=", jencode({
project = _G.PROJECT,
version = _G.VERSION,
sn = _G.get_device_sn and _G.get_device_sn(),
sn_state = sn.state(),
lock = sn.locked() and 1 or 0,
imei = sn.imei(),
uid = sn.uid(),
imsi = mval("imsi"),
iccid = mval("iccid"),
csq = mval("csq"),
rsrp = mval("rsrp"),
server = mq and mq.host or nil,
baud = pc and pc.baud or cfg.BAUD,
slave = pc and pc.slave or cfg.SLAVE_ADDR,
regs = pc and #(pc.regs or {}) or 0,
}))
end)


M.reg("R:MODE", function()
reply_json("RET:MODE=", jencode(ctrl.status()))
end)

M.reg("W:MODE", function(arg)
local v = trim(arg):gsub("^%s+", ""):gsub("%s+$", ""):lower()
if v == "stop" then v = MODE_IDLE end


local ok, msg, cleared, notcleared = ctrl.switch_mode(v)
if not ok then return M.reply("RET:FAIL:MODE:" .. tostring(msg)) end


up_reset("W:MODE 切档")





local segs = {}
local s1, s2 = mode_seg("cleared", cleared), mode_seg("notcleared", notcleared)
if s1 then segs[#segs + 1] = s1 end
if s2 then segs[#segs + 1] = s2 end
if #segs == 0 then
M.reply("RET:MODE=OK")
else
M.reply("RET:MODE=OK;" .. table.concat(segs, ";"))
end
end)

M.reg("R:CFG", function()

local slot = (ctrl.get_mode() == "platform") and SLOT_PULL or SLOT_POLL



local loader = (slot == SLOT_PULL) and cfgstore.load_pull or cfgstore.load_poll
local cfg, lerr = loader()




if lerr then return M.reply("RET:FAIL:CFG:" .. lerr) end




local src = (slot == SLOT_PULL) and cfgstore.pull_src() or cfgstore.poll_src()







local sent_ok, ferr = cfg_reply_stream(cfg, slot, src)
if not sent_ok then
if cfgstore.drop_cache then pcall(cfgstore.drop_cache) end
collectgarbage("collect")
collectgarbage("collect")
sent_ok, ferr = cfg_reply_stream(cfg, slot, src)
end
if not sent_ok then return M.reply("RET:FAIL:CFG:应答拼不出来: " .. tostring(ferr)) end
end)

M.reg("W:CFG", function(arg)
if blocked_while_detecting("CFG") then return end

up_reset("W:CFG")
trc_begin(#arg)







if #arg > 4096 then collectgarbage("collect") end
trc_sample("gc")
local t, jerr = jdecode_err(arg)
trc_sample("decoded")


if not t then return M.reply("RET:FAIL:CFG:" .. jerr) end
local ok, reason = commit_config(t)
if not ok then return M.reply("RET:FAIL:CFG:" .. reason) end
M.reply("RET:CFG=OK")
end)






























local UP_PIECE_MAX  = 2048
local UP_PIECES_MAX = 32      -- n 的上限: 32 片 x 每片几十行, 远超 128 点
local UP_ROWS_MAX   = 200     -- 暂存行数上限(和 cfg.lua 的 MAX_REGS 同量级)





















local function commit_free_need(n_pieces, mode)
local rows = math.min(n_pieces * 8, UP_ROWS_MAX)
local base = (mode == "manual" or mode == "platform") and (16 * 1024) or (7 * 1024)
return base + rows * 96
end

local function up_fail(i, why)
log.warn("cmd", "CSHARD 第" .. i .. "片拒收:", why)
return M.reply("RET:FAIL:CSHARD:" .. why)
end












M.reg("W:CBEGIN", function(arg)
if blocked_while_detecting("CBEGIN") then return end
if cbegin_guard then
local no = cbegin_guard()
if no then return M.reply("RET:FAIL:CBEGIN:" .. no) end
end
local c = arg:find(",", 1, true)
local n = tonumber(c and arg:sub(1, c - 1) or arg)
if not n or n < 1 or n > UP_PIECES_MAX then
return M.reply("RET:FAIL:CBEGIN:片数非法(1.." .. UP_PIECES_MAX .. ")")
end



local budget = c and tonumber(arg:sub(c + 1)) or UP_PIECE_MAX
if budget < 64 or budget > UP_PIECE_MAX + 256 then
return M.reply("RET:FAIL:CBEGIN:单行预算 " .. tostring(budget)
.. "B 不在 64.." .. (UP_PIECE_MAX + 256) .. " 之间")
end
up_reset("W:CBEGIN")
up.on, up.n, up.got, up.mode = true, n, 0, ctrl.get_mode()
local used = lua_used()          -- 先取水位的数, 再去试分配(探测本身吃块)



if iot and iot.hold then pcall(iot.hold, true) end
local did = make_room()
hold_arm()
local mx = max_block({ 1024, 2048, 3072, 4096, 6144, 8192 })




collectgarbage("collect")
local used2, total2 = lua_used()
local free2 = (used2 and total2) and (total2 - used2) or nil
log.info("cmd", "分片上传开场 n=" .. n .. " mode=" .. tostring(up.mode)
.. " 腾出[" .. table.concat(did, " ") .. "] max=" .. mx
.. " used=" .. tostring(used) .. " free=" .. tostring(free2))
if mx < budget then


up_reset("CBEGIN 水位不够")
up_denied_at = now_s()          -- 见 CSHARD 第 1 片的兼容路
hold_restore("CBEGIN 水位不够")
return M.reply("RET:FAIL:CBEGIN:腾完水仍接不住 " .. budget
.. "B 的单行(最大连续块只有 " .. mx .. "B), 重启设备后立刻保存, 或把表改小")
end

local need = commit_free_need(n, up.mode)
if free2 and free2 < need then
up_reset("CBEGIN 提交余量不够")
up_denied_at = now_s()          -- 见 CSHARD 第 1 片的兼容路
hold_restore("CBEGIN 提交余量不够")
return M.reply("RET:FAIL:CBEGIN:剩 " .. math.floor(free2 / 1024)
.. "KB 不够提交这 " .. n .. " 片(要 " .. math.ceil(need / 1024)
.. "KB), 重启设备后立刻保存, 或把表改小")
end

up_denied_at = 0

M.reply("RET:CBEGIN=OK max:" .. mx .. " used:" .. tostring(used))
end)

M.reg("W:CSHARD", function(arg)
if blocked_while_detecting("CSHARD") then return end


local c = arg:find(",", 1, true)
if not c then return up_fail(0, "缺 , 分隔") end
local i, n = arg:sub(1, c - 1):match("^(%d+)/(%d+)$")
i, n = tonumber(i), tonumber(n)
if not i or not n then return up_fail(0, "片号不是 i/n") end
if i < 1 or n < 1 or i > n then return up_fail(i, "片号超范围 n=" .. n) end
if n > UP_PIECES_MAX then return up_fail(i, "片数超上限 " .. UP_PIECES_MAX) end
local body = arg:sub(c + 1)
if #body > UP_PIECE_MAX then
return up_fail(i, "单片太大 " .. #body .. ">" .. UP_PIECE_MAX)
end

if i == 1 and up.on and up.n == n and up.got == 0 then


log.info("cmd", "第 1 片接上 CBEGIN 开的会话 n=" .. n .. " mode=" .. tostring(up.mode))
elseif i == 1 then


local dt = now_s() - up_denied_at
if up_denied_at > 0 and dt >= 0 and dt < 30 then
return up_fail(i, "开场刚被水位闸拒过(" .. dt
.. " 秒前), 先重启设备再保存, 别跳过 W:CBEGIN")
end



up_reset("CSHARD 第 1 片")
up.on, up.n, up.mode = true, n, ctrl.get_mode()
log.info("cmd", "分片上传开始 n=" .. n .. " mode=" .. tostring(up.mode))
elseif not up.on then
return up_fail(i, "没有上传会话, 先发第 1 片")
elseif up.n ~= n then
local why = "片数和正在收的那次不一样(n=" .. up.n .. " 收到 " .. n .. ")"
up_reset("片数变了")
return up_fail(i, why)
elseif i == up.got then


log.info("cmd", "第" .. i .. "片重复到达, 已按原样回 OK")
hold_touch()
return M.reply("RET:CSHARD=" .. i .. "=OK")
elseif i ~= up.got + 1 then
local want = up.got + 1
up_reset("顺序断了")
return up_fail(i, "顺序不对, 下一片应该是 " .. want)
end

local rows, jerr = jdecode_err(body)
if not rows then
up_reset("片解码失败")
return up_fail(i, jerr)
end
if type(rows) ~= "table" then
up_reset("片不是数组")
return up_fail(i, "片不是 JSON 数组")
end



for k = 1, #rows do
if type(rows[k]) ~= "table" then
up_reset("第 " .. k .. " 项不是对象")
return up_fail(i, "数组第 " .. k .. " 项不是对象")
end
if #up.rows >= UP_ROWS_MAX then
up_reset("暂存行数超上限")
return up_fail(i, "行数超上限 " .. UP_ROWS_MAX)
end



local nr, rerr = row_norm(rows[k])
if not nr then
up_reset("第 " .. k .. " 项非法")
return up_fail(i, "第 " .. k .. " 项非法: " .. tostring(rerr))
end
up.rows[#up.rows + 1] = nr
end
up.got = i
up.bytes = up.bytes + #body
hold_touch()      -- 有进展就把"静默 60 秒"的计时归零





collectgarbage("collect")
M.reply("RET:CSHARD=" .. i .. "=OK")
end)





M.reg("W:CFINISH", function(arg)
if blocked_while_detecting("CFINISH") then return end
if not up.on then
return M.reply("RET:FAIL:CFINISH:没有上传会话, 先发 W:CSHARD")
end
local c = arg:find(",", 1, true)
local n = c and tonumber(arg:sub(1, c - 1)) or nil
if not n then
up_reset("CFINISH 缺 n")
return M.reply("RET:FAIL:CFINISH:缺片数 n")
end
if n ~= up.n then
local why = "片数不符(上传时说是 " .. up.n .. ", 收尾说 " .. n .. ")"
up_reset("CFINISH 片数不符")
return M.reply("RET:FAIL:CFINISH:" .. why)
end
if up.got ~= up.n then



return M.reply("RET:FAIL:CFINISH:只收到 " .. up.got
.. "/" .. up.n .. " 片, 补发第 " .. (up.got + 1) .. " 片起")
end
if ctrl.get_mode() ~= up.mode then

local why = "上传途中模式从 " .. tostring(up.mode) .. " 变成了 "
.. tostring(ctrl.get_mode()) .. ", 这" .. up.n .. "片作废, 重新上传"
up_reset("CFINISH 时模式变了")
return M.reply("RET:FAIL:CFINISH:" .. why)
end
local base, jerr = jdecode_err(arg:sub(c + 1))
if not base then
up_reset("CFINISH 解码失败")
return M.reply("RET:FAIL:CFINISH:" .. jerr)
end
if type(base) ~= "table" then
up_reset("CFINISH 不是对象")
return M.reply("RET:FAIL:CFINISH:收尾字段不是 JSON 对象")
end



base.regs = up.rows
local rows_n, bytes_n = #up.rows, up.bytes + #arg
up_reset("CFINISH 提交", true)



collectgarbage("collect")
collectgarbage("collect")
trc_begin(bytes_n)
local ok, reason = commit_config(base)

if not ok then



hold_restore("CFINISH 提交失败")
return M.reply("RET:FAIL:CFG:" .. reason)
end


hold_restore("CFINISH 提交")








local free_now = lua_free()
if free_now and free_now < 16 * 1024 then collectgarbage("collect") end
log.info("cmd", "分片上传提交完成 rows=" .. rows_n)






M.reply("RET:CFINISH=OK")
end)



M.reg("W:CSABORT", function()
local n = up.on and up.got or 0
up_reset("W:CSABORT")



hold_restore("W:CSABORT")
if n > 0 then log.info("cmd", "分片上传被放弃, 已暂存 " .. n .. " 片") end
M.reply("RET:CSABORT=OK")
end)

M.reg("R:REG", function()








local regs
local pm = pollmod(false)
if pm then regs = pm.get_regs() end
if type(regs) ~= "table" or #regs == 0 then
local slot = (ctrl.get_mode() == "platform") and SLOT_PULL or SLOT_POLL
local loader = (slot == SLOT_PULL) and cfgstore.load_pull or cfgstore.load_poll
local c, lerr = loader()
if lerr then return M.reply("RET:FAIL:REG:" .. tostring(lerr)) end
if c and type(c.regs) == "table" and #c.regs > 0 then regs = c.regs end
end


local ok, jerr = reply_array_stream("RET:REG=", regs or {})
if not ok then
collectgarbage("collect")
collectgarbage("collect")
ok, jerr = reply_array_stream("RET:REG=", regs or {})
end
if not ok then return M.reply("RET:FAIL:REG:" .. tostring(jerr)) end
end)














local ESC = { ['"'] = '\\"', ['\\'] = '\\\\', ['\b'] = '\\b',
['\f'] = '\\f', ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t' }
local function jstr(v)
local s = tostring(v)
if not s:find('[%c"\\]') then return '"' .. s .. '"' end
local esc = s:gsub('[%c"\\]', function(c)
return ESC[c] or string.format('\\u%04x', c:byte())
end)
return '"' .. esc .. '"'
end


local function jnum(v)
if type(v) ~= "number" then return jstr(v) end
if v ~= v or v == math.huge or v == -math.huge then return "null" end
return tostring(v)
end

M.reg("R:VAL", function()



if rtos then
local okm, total, used = pcall(rtos.meminfo, "lua")
if okm and type(total) == "number" and type(used) == "number"
and total - used < 32768 then
pcall(collectgarbage, "collect")
end
end
local started, i = false, 0
local function put(s)
if not started then
started = true
pcall(uart.write, UART_ID, "RET:VAL=[")
end
pcall(uart.write, UART_ID, s)
end
local ok, err = pcall(function()
for alias, d in collector.each_by_addr() do
local row = '{"name":' .. jstr(alias)
.. ',"addr":' .. jnum(d.addr)
.. ',"value":' .. jnum(d.value)
.. ',"ts":' .. jnum(d.ts)
.. ',"dtype":' .. jstr(d.dtype or "") .. '}'
if i > 0 then put(",") end
put(row)
i = i + 1
end
end)
if not ok then


if not started then
return M.reply("RET:FAIL:VAL:第 1 行拼装失败: " .. brief(err) .. pool_tag())
end


pcall(uart.write, UART_ID, "\r\n")
log.warn("cmd", "R:VAL 发送中途失败(第", i + 1, "行):", brief(err))
return true
end
if i == 0 then return M.reply("RET:VAL=[]") end
pcall(uart.write, UART_ID, "]\r\n")
return true
end)



local function stat_parts()
local parts = {}
local m = ctrl.status()
if m then parts[#parts + 1] = '"mode":' .. jencode(m) end
local d = collector.stats()
if d then parts[#parts + 1] = '"data":' .. jencode(d) end
if guard then parts[#parts + 1] = '"guard":' .. jencode(guard.status()) end
local it = iot and iot.status() or nil
if it then







local j = jencode(it)
parts[#parts + 1] = '"mqtt":' .. j
end
return parts
end


M.reg("R:STAT", function()




reply_json("RET:STAT=", stat_parts())
end)


function M._stat_reply()
local parts = stat_parts()
return parts, json_reply_str("RET:STAT=", parts)
end


M.reg("W:PULLCFG", function()
if not iot then return M.reply("RET:FAIL:PULLCFG:iot 不可用") end
if iot.pulling() then return M.reply("RET:PULLCFG=BUSY") end
local ok, err = iot.pull_start()
if not ok then return M.reply("RET:FAIL:PULLCFG:" .. tostring(err)) end
M.reply("RET:PULLCFG=started")
end)

M.reg("R:PULLCFG", function()
if not iot then return M.reply("RET:FAIL:PULLCFG:iot 不可用") end
reply_json("RET:PULLCFG=", jencode(iot.pull_status()))
end)





M.reg("W:CLRPULL", function()
if not cfgstore then return M.reply("RET:FAIL:CLRPULL:cfgstore 不可用") end

if iot and iot.pulling() then
return M.reply("RET:FAIL:CLRPULL:平台正在拉取中, 稍后重试")
end
local ok, err, wrote = cfgstore.clear_pull()
if not ok then return M.reply("RET:FAIL:CLRPULL:" .. tostring(err)) end
up_reset("W:CLRPULL")


log.info("cmd", string.format("W:CLRPULL cleared=%s", tostring(wrote)))
if wrote then return M.reply("RET:CLRPULL=OK;cleared:platform 配置")
else return M.reply("RET:CLRPULL=OK;cleared:") end
end)




M.reg("W:CLRINFER", function()
if not cfgstore then return M.reply("RET:FAIL:CLRINFER:cfgstore 不可用") end
local ok, err, wrote = cfgstore.clear_infer()
if not ok then return M.reply("RET:FAIL:CLRINFER:" .. tostring(err)) end
log.info("cmd", string.format("W:CLRINFER cleared=%s", tostring(wrote)))
if wrote then return M.reply("RET:CLRINFER=OK;cleared:sniff 推断表")
else return M.reply("RET:CLRINFER=OK;cleared:") end
end)




M.reg("W:CLRPOLL", function()
if not cfgstore then return M.reply("RET:FAIL:CLRPOLL:cfgstore 不可用") end
local ok, err, wrote = cfgstore.clear_poll()
if not ok then return M.reply("RET:FAIL:CLRPOLL:" .. tostring(err)) end
up_reset("W:CLRPOLL")
log.info("cmd", string.format("W:CLRPOLL cleared=%s", tostring(wrote)))
if wrote then return M.reply("RET:CLRPOLL=OK;cleared:manual 配置")
else return M.reply("RET:CLRPOLL=OK;cleared:") end
end)


M.reg("R:MQTT", function()
local e = mqtt_cfg.effective(device_id_str())
reply_json("RET:MQTT=", jencode({
cfg = e.cfg,
auto_pass = e.cfg.auto and e.cfg.auto.pass or "",
manual_on = e.cfg.manual_on,
pub = e.pub,
sub = e.sub,
ready = e.ready,
err = e.err,
stat = iot and iot.status() or nil,
}))
end)


M.reg("R:NET", function()
if not mobile then return M.reply("RET:NET=mobile unavailable") end
local st = mobile.status() or -1
local c = (st==1 or st==5) and mobile.scell() or nil
M.reply(string.format("RET:NET=iccid:%s;imsi:%s;imei:%s;num:%s;status:%d;csq:%s;rsrp:%s;rsrq:%s;snr:%s;band:%s;tac:%s;eci:%s;ip:%s",
tostring(mobile.iccid()), tostring(mobile.imsi()), tostring(mobile.imei()),
tostring(mobile.number()), st,
tostring(mobile.csq()), tostring(mobile.rsrp()), tostring(mobile.rsrq()),
tostring(mobile.snr()),
tostring(c and c.band), tostring(c and c.tac), tostring(c and c.eci),
tostring(socket.localIP() or "-")))
end)


M.reg("R:IOT", function()
if not iot then return M.reply("RET:IOT=iot unavailable") end
local s = iot.status()
M.reply(string.format("RET:IOT=want:%d;conn:%d;sub:%d;sn:%s;host:%s:%s;manual:%d;pub:%s;subt:%s;ok:%d;fail:%d;bo:%d;err:%s;last:%s",
s.want_run and 1 or 0, s.connected and 1 or 0, s.subscribed and 1 or 0,
tostring(s.device_id), tostring(s.host), tostring(s.port),
s.manual_on and 1 or 0, tostring(s.pub), tostring(s.sub),
s.published or 0, s.failed or 0, s.backoff or 0,
tostring(s.last_err or s.reject_reason or "-"), tostring(s.last_pub or "-")))
end)

M.reg("W:MQTT", function(arg)
if not iot then return M.reply("RET:FAIL:MQTT:no iot") end
local t = jdecode(arg)
if not t then return M.reply("RET:FAIL:MQTT:bad json") end
local ok, err = iot.apply_cfg(t)
if ok then M.reply("RET:MQTT=OK") else M.reply("RET:FAIL:MQTT:" .. tostring(err)) end
end)




M.reg("W:BIND", function(arg)
local t = jdecode(arg)
if not t then

t = {}
for k, v in tostring(arg or ""):gmatch("([%w_]+)=([^&,\r\n]*)") do t[k] = v end
end
local okm, lk = pcall(require, "iot/vkboxlite_link")
if not okm or not lk then return M.reply("RET:FAIL:BIND:no module") end
local ok, err = lk.set_binding(t)
if not ok then return M.reply("RET:FAIL:BIND:" .. tostring(err)) end
log.info("cmd", "W:BIND ok bindingId=" .. tostring(t.bindingId))
M.reply("RET:BIND=OK")
end)


M.reg("R:BIND", function()
local okm, lk = pcall(require, "iot/vkboxlite_link")
if not okm or not lk then return M.reply("RET:FAIL:BIND:no module") end
reply_json("RET:BIND=", jencode(lk.status()))
end)






M.reg("W:APPLYTEST", function(arg)
local n = tonumber(trim(arg)) or 60
local okm, lk = pcall(require, "iot/vkboxlite_link")
if not okm or not lk then return M.reply("RET:FAIL:APPLYTEST:no module") end
local ok, err = lk.self_test(n)
if not ok then return M.reply("RET:FAIL:APPLYTEST:" .. tostring(err)) end
M.reply("RET:APPLYTEST=OK;" .. tostring(err))
end)


M.reg("W:MQTTRC", function()
if not iot then return M.reply("RET:FAIL:MQTTRC:no iot") end
iot.kick()
M.reply("RET:MQTTRC=OK")
end)

M.reg("R:REPORT", function()
if not iot then return M.reply("RET:FAIL:REPORT:no iot") end
iot.report_now()
M.reply("RET:REPORT=OK")
end)






M.reg("W:BOOTMODE", function(arg)
local m = trim(arg):lower()
local ok, err = cfgstore.save_sys({ boot_mode = m })
if not ok then return M.reply("RET:FAIL:BOOTMODE:" .. tostring(err)) end

local cleared = {}
if m == MODE_MANUAL then

local ok1, _, w1 = cfgstore.clear_pull()
if ok1 and w1 then cleared[#cleared + 1] = "platform" end
local ok2, _, w2 = cfgstore.clear_infer()
if ok2 and w2 then cleared[#cleared + 1] = "sniff" end
elseif m == MODE_PLATFORM then

local ok1, _, w1 = cfgstore.clear_poll()
if ok1 and w1 then cleared[#cleared + 1] = "manual" end
local ok2, _, w2 = cfgstore.clear_infer()
if ok2 and w2 then cleared[#cleared + 1] = "sniff" end
elseif m == MODE_SNIFF then

local ok1, _, w1 = cfgstore.clear_poll()
if ok1 and w1 then cleared[#cleared + 1] = "manual" end
local ok2, _, w2 = cfgstore.clear_pull()
if ok2 and w2 then cleared[#cleared + 1] = "platform" end
end

if #cleared > 0 then
M.reply("RET:BOOTMODE=OK;cleared:" .. table.concat(cleared, "+"))
else
M.reply("RET:BOOTMODE=OK")
end
end)


M.reg("R:SALIAS", function()
reply_json("RET:SALIAS=", jencode(cfgstore.load_alias()))
end)


M.reg("W:SALIAS", function(arg)
local t = jdecode(arg)
if not t then return M.reply("RET:FAIL:SALIAS:bad json") end
local function s(v) if type(v) == "string" then return v end return "" end
local key = s(t.key)
if not key:match("^reg%d+$") then
return M.reply("RET:FAIL:SALIAS:bad key(要 reg<addr>)")
end
local ok, err = cfgstore.set_alias(key, s(t.id), s(t.name))
if not ok then return M.reply("RET:FAIL:SALIAS:" .. tostring(err)) end

local addr = tonumber(key:match("^reg(%d+)$"))
local mon = monmod(false)   -- sniff 没跑过就没有推断行要改, 不为此加载
if addr and mon and mon.update_row_name then
pcall(mon.update_row_name, addr, s(t.name), s(t.id), s(t.dtype))
end
M.reply("RET:SALIAS=OK")
end)

M.reg("R:BOOTMODE", function()



local sysc = cfgstore and cfgstore.load_sys()
M.reply("RET:BOOTMODE=" .. (sysc and sysc.boot_mode or "idle"))
end)












M.reg("R:FRAMES", function(arg)
local n = 20
if arg then
local v = tonumber(arg)
if v then n = math.floor(v) end
end
if n < 1 then n = 1 end
if n > 50 then n = 50 end

local mon = monmod(true)
if not mon then return reply_json("RET:FRAMES=", "[]") end
reply_json("RET:FRAMES=", jencode(mon.recent_frames(n)))
end)











M.reg("R:INFER", function(arg)
local off, n = 0, nil
if arg and arg ~= "" then
local a, b = arg:match("^(%d*)%s*,%s*(%d*)")
if a then
off = tonumber(a) or 0
n = tonumber(b)
else
local v = tonumber(arg)
if v then off = v end
end
end
local mon = monmod(true)
if not mon then return M.reply("RET:FAIL:INFER:bus/mon 加载失败") end

mon.set_infer_view(off, n)
reply_big("RET:INFER=", jencode(iot.attach_names(mon.infer_page(off, n))))
end)







M.reg("W:INFERWATCH", function(arg)
local on = (arg == "1" or arg == "on" or arg == "true")







local mon = monmod(on)
if not mon then
if not on then return M.reply("RET:INFERWATCH=false") end
return M.reply("RET:FAIL:INFERWATCH:bus/mon 加载失败")
end
mon.set_infer_watch(on)
M.reply("RET:INFERWATCH=" .. tostring(on))
end)









M.reg("R:AUTODETECT", function(arg)

local mon = monmod(false)
if arg == "restart" then
if not (mon and mon.is_running()) then
return M.reply("RET:FAIL:AUTODETECT:not in sniff mode")
end


if cfgstore and cfgstore.clear_alias then pcall(cfgstore.clear_alias) end

if cfgstore and cfgstore.clear_infer then pcall(cfgstore.clear_infer) end
local ok, err = mon.restart_detect()
if not ok then
return M.reply("RET:FAIL:AUTODETECT:" .. tostring(err))
end
return M.reply("RET:AUTODETECT=BUSY")
end
if not (mon and mon.is_running()) then
return M.reply("RET:FAIL:AUTODETECT:not in sniff mode")
end
if mon.is_detecting() then
return M.reply("RET:AUTODETECT=BUSY")
end
local last = mon.detect_result()
if last then
return reply_json("RET:AUTODETECT=", jencode({
baud = last.baud, databits = last.databits,
stopbits = last.stopbits, parity = last.parity,
fallback = last.fallback or false,  -- Q2: 区分命中 vs 兜底 cfg.BAUD
}))
end
mon.request_detect()
M.reply("RET:AUTODETECT=BUSY")
end)











cbegin_guard = function()
if ctrl.get_mode() == "sniff" then
return "sniff 档在靠 poll/collector 做推断, W:CBEGIN 不能在这儿停轮询腾水; 要改配置先切 manual 或 platform"
end
return nil
end
end















local function reg_debug_cmds()
TR_ON = true                   -- 打开 W:CFG 的分阶段采样(见文件顶部说明)
M.reg("W:GC", function()
collector.trim_cache()
collectgarbage("collect")
collectgarbage("collect")
if iot then iot.kick() end
M.reply("RET:GC=OK")
end)



















M.reg("R:MEM", function()
local p = {}
p[#p + 1] = "mode:" .. tostring(ctrl.get_mode())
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



local last_ok, first_fail = max_block({ 1024, 2048, 3072, 4096, 6144, 8192, 12288, 16384 })
p[#p + 1] = string.format("max:%d fail:%d", last_ok, first_fail)
M.reply("RET:MEM=" .. table.concat(p, " "))
end)


















M.reg("W:FS", function()
local p, verdict = {}, "?"

















local ENV = _ENV or _G -- 5.1 上没有 _ENV(取到 nil), 退回 _G
local function env_get(n)
local ok, v = pcall(function() return ENV[n] end)
if not ok then return nil, "raise" end
return v, type(v)
end
local function look(n)
local _, t = env_get(n)
local tr = util.try(n)
return n .. "(env:" .. t .. " raw:" .. type(rawget(ENV, n))
.. " try:" .. type(tr) .. ")"
end
p[#p + 1] = look("io")
p[#p + 1] = look("os")
local io_lib = (env_get("io"))
local os_lib = (env_get("os"))

local function is_lib(t)
return type(t) == "table" or type(t) == "userdata"
end
local function fn(t, n)
if not is_lib(t) then return "no-lib" end

local ok, v = pcall(function() return t[n] end)
if not ok then return "index-raise" end
return tostring(type(v))
end
p[#p + 1] = "open:" .. fn(io_lib, "open")
p[#p + 1] = "fsstat:" .. fn(io_lib, "fsstat")
p[#p + 1] = "exist:" .. fn(io_lib, "exists")
p[#p + 1] = "fsize:" .. fn(io_lib, "fileSize")
p[#p + 1] = "rm:" .. fn(io_lib, "remove")
p[#p + 1] = "ren:" .. fn(os_lib, "rename")
if rtos then p[#p + 1] = "rtos.fsinfo:" .. tostring(type(rtos.fsinfo)) end



local function nums(t)
local out = {}
for i = 1, #t do
if type(t[i]) == "number" then out[#out + 1] = t[i] end
end
return out
end
local space = "?"
if fn(io_lib, "fsstat") == "function" then
local pack = { pcall(io_lib.fsstat, "/") }
local n = nums(pack)
if #pack >= 1 and pack[1] and #n >= 2 then


local tot, free
if #n >= 3 then
tot, free = n[1] * n[3], (n[1] - n[2]) * n[3]
else
tot, free = n[1], n[1] - n[2]
end
if free < 0 then free = -1 end
space = string.format("%dK/%dK", math.floor(free / 1024),
math.floor(tot / 1024))
local raw = {}
for i = 1, #n do raw[i] = tostring(n[i]) end
p[#p + 1] = "fs=" .. table.concat(raw, ",")
else
space = "stat-fail"
end
end
p[#p + 1] = "free:" .. space


local blob = nil
if fn(io_lib, "open") ~= "function" then


p[#p + 1] = "blob:skip"
verdict = "B:NO(没有io.open)"
else
local ok, s = pcall(string.rep, "x", 8192)
if ok and type(s) == "string" and #s == 8192 then blob = s end
if not blob then
p[#p + 1] = "blob:FAIL-8K"
verdict = "B:NO-MEM(8KB申请不到)"
else
local done, open_nil = false, false
for _, tmp in ipairs({ "/vk_probe.tmp", "vk_probe.tmp" }) do
if not done then
local bin = tmp:gsub("tmp$", "bin")
local r = { path = tmp:sub(1, 1) }
local f = io_lib.open(tmp, "wb")
if not f then
r.w = "open-nil"
open_nil = true
else
local wok = f:write(blob)
f:close()
r.w = wok and "ok" or "write-fail"
local sz = io_lib.fileSize and io_lib.fileSize(tmp) or -1
r.wsz = tostring(sz)
if fn(os_lib, "rename") == "function" then
r.ren = tostring(os_lib.rename(tmp, bin))
else
r.ren = "no-rename"
end
local g = io_lib.open(bin, "rb")
if g then
local got = g:read("*a") or ""
g:close()
r.rsz = tostring(#got)
else
r.rsz = "read-fail"
end
if io_lib.remove then
io_lib.remove(bin)
io_lib.remove(tmp)
end
if io_lib.exists then
r.left = tostring(io_lib.exists(tmp) or io_lib.exists(bin))
end



done = (r.w == "ok" and r.rsz == "8192")
end
local q = {}
for k, v in pairs(r) do q[#q + 1] = k .. "=" .. v end
table.sort(q)
p[#p + 1] = "probe:" .. table.concat(q, " ")
end
end
if done then
verdict = "B:YES"
elseif open_nil then
verdict = "B:NO(open返回nil)"
else
verdict = "B?:写了没读回8192"
end
end
end
log.info("fs", "probe", verdict, space)
M.reply("RET:FS=" .. table.concat(p, " ") .. " =>" .. verdict)
end)








M.reg("R:CTRACE", function()
if not TR then return M.reply("RET:CTRACE=empty (还没发过 W:CFG)") end
local one = trc_line(TR_LAST, "#1")
if one then M.reply("RET:CTRACE=" .. one) end
M.reply("RET:CTRACE=" .. trc_line(TR, "#2"))
end)

M.reg("W:RAWTEST", function(arg)
if blocked_while_detecting("RAWTEST") then return end
local poll = pollmod(true)
if not poll then return M.reply("RET:FAIL:RAWTEST:bus/poll 不可用") end
local a, b, c = arg:match("^%s*(%d*)%s*,?%s*(%d*)%s*,?%s*(%d*)%s*$")
local r, err = poll.probe_raw(
a ~= "" and tonumber(a) or nil,
b ~= "" and tonumber(b) or nil,
c ~= "" and tonumber(c) or nil)
if not r then return M.reply("RET:FAIL:RAWTEST:" .. tostring(err)) end
M.reply(string.format("RET:RAWTEST tx_ok=%s tx=%s rx_len=%d parsed=%s rx=%s",
tostring(r.tx_ok), r.tx_hex, r.rx_len, tostring(r.parsed),
r.rx_hex == "" and "(空)" or r.rx_hex))
if not r.tx_ok then
log.warn("cmd", "RAWTEST uart.write 失败:", r.tx_err)
elseif r.rx_len == 0 then
log.warn("cmd", "RAWTEST 无任何回字节: 查 AB线/从机地址/波特率/DE极性/从机是否上电")
elseif not r.parsed then
log.warn("cmd", "RAWTEST 有字节但 CRC 不过: 查 波特率/校验位/停止位/AB线序")
end
end)

M.reg("W:RING", function(arg)


local on = (arg == "1" or arg == "on" or arg == "true")
collector.ring_enable(on)
M.reply("RET:RING=" .. tostring(on))
end)

M.reg("R:RING", function()
local out = collector.get_ring()
reply_json("RET:RING=", jencode(out))
end)

end -- R:FRAMES/R:INFER/R:AUTODETECT 已转正到 reg_cmds (2026-10, 见上面说明)

function M.handle(line)
if type(line) ~= "string" then return false end






local eq = line:find("=", 1, true)
local fn, arg
if eq then
fn = g_cmds[line:sub(1, eq - 1)]
if fn then arg = line:sub(eq + 1) end
else
fn = g_cmds[line]
arg = line
end
if not fn then return false end
local ok, err = pcall(fn, arg)
if not ok then
M.reply("RET:FAIL:handler error:" .. tostring(err))
end
return true
end

function M.init()
reg_cmds()




_G.cmd_push_infer = M.push_infer


if _G.DEBUG then reg_debug_cmds() end
local names = {}
for k in pairs(g_cmds) do names[#names + 1] = k end
table.sort(names)
log.info("cmd", "ready on VUART via prov hook, cmds:", table.concat(names, " "))
return true
end

_G.vcom_handle = function(line) return M.handle(line) end




M.commit_config = commit_config

return M
