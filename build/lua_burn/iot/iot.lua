local util = require "util"
local cfg = require "core/config"
local log = util.log()

local sys = util.get("sys")
local rtos = util.try("rtos")




local mqttcfg = require "iot/mqttcfg"
local pubsched = require "iot/pubsched"   -- 12-fix-4: 统一上报调度(节奏都在那管)
local collector = require "data/collector"
local cfgstore = require "cfg"




local link_mod, link_tried = nil, false
local function get_link()
if not link_tried then
link_tried = true
local ok, m = pcall(require, "iot/vkboxlite_link")
link_mod = ok and m or nil
if not link_mod then log.warn("iot", "vkboxlite_link 加载失败") end
end
return link_mod
end
local function get_codec() return util.try("iot/vkboxlite") end









local manual_mod, manual_tried = nil, false
local function get_manual()
if not manual_tried then
manual_tried = true
local ok, m = pcall(require, "iot/manual")
manual_mod = ok and m or nil
if not manual_mod then log.warn("iot", "iot/manual 加载失败") end
end
return manual_mod
end





local mon_mod
local mon_tried = false
local function monmod(load)
if load then
if not mon_tried then
mon_tried = true
local ok, m = pcall(require, "bus/mon")
mon_mod = ok and m or nil
if not mon_mod then log.warn("iot", "bus/mon 加载失败") end
end
return mon_mod
end
if not mon_tried then return nil end
return mon_mod
end


local EMPTY_MON = {
running = false, detecting = false, detected = nil, gen = 0, baud = 9600,
frames = 0, rsps = 0, reqs = 0, pending = 0, last_rx = 0, buf = 0,
rx_bytes = 0, errs = 0, alloc_err = 0, orphans = 0, paired = 0,
hist_aliases = 0, infer_rows = 0, infer_view_n = 32, infer_view_off = 0,
infer_clamped = 0, detect_round = 0, detect_fail = 0,
}
local function mon_status()
local m = monmod(false)
return (m and m.status()) or EMPTY_MON
end













local BIG_ALLOC_KB = 200




local poll
local function get_poll()
if not poll then
local ok, p = pcall(require, "bus/poll")
poll = ok and p or false
end
return poll or nil
end







local ctrl_mod
local function get_mode()
if ctrl_mod == nil then
local ok, p = pcall(require, "bus/ctrl")
ctrl_mod = ok and p or false
end
return (ctrl_mod and ctrl_mod.get_mode()) or "idle"
end





local function poll_slot()








local m = get_mode()
if m == "platform" then return "pull"
elseif m == "manual" then return "poll"
else return nil end
end








local function active_cfg()
local f = (poll_slot() == "pull") and cfgstore.load_pull or cfgstore.load_poll
local ok, c = pcall(f)
return (ok and c) or nil
end



















local function declared_rows()






local pm = get_poll()
if pm and pm.get_regs then
local okr, r = pcall(pm.get_regs)
if okr and type(r) == "table" and #r > 0 then return r end
end
local okq, cq = pcall(cfgstore.load_pull)
if okq and cq and cq.regs and #cq.regs > 0 then return cq.regs end
local ac = active_cfg()
local rows = (ac and ac.regs) or {}
if #rows > 0 then return rows end
local okp, c = pcall(cfgstore.load_poll)
if okp and c and c.regs and #c.regs > 0 then return c.regs end
return rows
end

local M = {}





function M.pullcfg_loaded()
return false
end

local S = {}





local function lane()
if S.lane_hint then return S.lane_hint end
local m = get_mode()
if m == "platform" or m == "pollpull" then return "platform" end
if m == "manual" then
return mqttcfg.load().manual_on and "manual" or "off"
end
return "off"
end















local function reclaim_if_high()
local kb = collectgarbage("count")
if kb > BIG_ALLOC_KB then
collectgarbage("collect")
S.reclaim_n = (S.reclaim_n or 0) + 1
log.warn("iot", string.format("reclaim before big alloc: lua=%.1fKB -> collected", kb))
return true
end
return false
end


local function reset_state()




for k in pairs(S) do S[k] = nil end
local fresh = {
want_run = false, connected = false, subscribed = false,





hold = false, client = nil, dirty = false, backoff = 1,
published = 0, failed = 0, replied = 0, kick_flag = false,



build_fail = 0, reclaim_n = 0,
recv_pending = nil, pub = nil, sub = nil, subs = nil, device_id = nil,
last_pub = 0, last_err = nil, client_id = nil, user = nil,
reject_reason = nil,
pull = {
state = "idle", msg = "", result = nil, deadline = 0,
msg_id = nil, replied = false,



src = nil,
seen = 0,              -- OS time，收到这份配置的时间
},
pull_payload = nil,



push_n = 0, push_err = nil,
autosaved = false, autosave_at = 0, autosave_regs = 0,




meta_sig = nil, topo_sig = nil, res_at = 0,





topo_at = -1e9,



topo_sent_at = nil,



topo_fail_at = nil,
topo_fail_n = 0,



topo_ack_props = nil,




topo_sent_props = nil,
topo_prop_sig = nil,
topo_sent_sig = nil,



census_at = -1e9,


gc_at = -1e9, gc_trig = 0,

census_prev = nil,
busy_s = 0, span_s = 0,



hello_at = 0,

lbs = nil, lbs_at = 0,
}
for k, v in pairs(fresh) do S[k] = v end
end

local function device_id()
local ok, snc = pcall(require, "sn/sn")
if ok and snc and snc.state() == "ready" then
return _G.get_device_sn and _G.get_device_sn()
end
return nil
end





local function default_client_id(did)
if not did or did == "" then return did end
return did .. "_"
end













local alias_map_cache = nil
local alias_map_key = nil
local function alias_map(c)
local key = tostring(cfgstore.version()) .. ":" .. tostring(poll_slot())
if alias_map_cache and alias_map_key == key then return alias_map_cache end
c = c or active_cfg()
local m = {}
if c and c.regs then
for _, r in ipairs(c.regs) do m[r.name] = r.alias or r.name end
end
alias_map_cache = m
alias_map_key = key
return m
end




function M.drop_alias_cache()
alias_map_cache, alias_map_key = nil, nil
end




















function M.attach_names(inf)
if type(inf) ~= "table" or type(inf.regs) ~= "table" then return inf end
local amap = alias_map()
local smap = cfgstore.alias_map()   -- sniff 别名表 (用户起的名字)
local names = {}
for _, a in ipairs(inf.regs) do
local k = "reg" .. tostring(a.addr or "")
local id, name

local rowName = a.name or ""
local rowId = a.id or ""
if rowName ~= "" or rowId ~= "" then
id = (rowId ~= "") and rowId or k
name = (rowName ~= "") and rowName or id
else

local sa = smap[k]
if sa then
local sid = sa.id or ""
local snm = sa.name or ""
id = (sid ~= "") and sid or k
name = (snm ~= "") and snm or id
else
id = k
name = amap[k] or k   -- 没配 alias 时 = 本身, 与 U4 上报完全一致
end
end

if id ~= k or name ~= k then
names[k] = { id = id, name = name }
end
end

local out = {}
for k, v in pairs(inf) do out[k] = v end
out.regs = inf.regs   -- 同一个数组, 不复制
out.names = names
return out
end





local function build_platform_items()
pcall(collector.trim_cache)
local items = {}
local now = os.time()
for k, d in pairs(collector.get_all_latest()) do
local v = d.value
if type(v) == "number" then
items[#items + 1] = {
id = k, value = v,
sampledAt = (tonumber(d.ts) or now) * 1000,
}
end
end
return items
end

local function platform_publish()
local lk = get_link()
if not lk or not lk.is_connected() then return false, "未连接" end
local items = build_platform_items()
if #items == 0 then return true, "no data" end
local ok, err = lk.publish_telemetry(items)
if ok then
S.published = (S.published or 0) + 1
S.last_pub = os.time()
S.dirty = false
S.last_err = nil
pubsched.sent("prop")
else
S.failed = (S.failed or 0) + 1
S.last_err = tostring(err)
end
return ok, err
end




local function platform_on_apply(parsed)
if type(parsed) ~= "table" or not parsed.props or #parsed.props == 0 then
return false, "empty config"
end
local pm = get_poll()
if pm and pm.is_running() then pcall(pm.stop) end








local okc, collector = pcall(require, "data/collector")
if okc and collector and collector.clear_all then pcall(collector.clear_all) end
local base = (cfgstore.load_pull_head and cfgstore.load_pull_head()) or nil
if cfgstore.drop_cache then pcall(cfgstore.drop_cache) end
collectgarbage("collect")
collectgarbage("collect")
local codec = get_codec()
if not codec then return false, "vkboxlite 编解码不可用" end
local pc = codec.to_poll(parsed, base or {})




local okcmd, apmod = pcall(require, "svc/apply")
if not okcmd or not apmod or not apmod.commit then
return false, "svc/apply 不可用: " .. tostring(apmod)
end
local ok, err = apmod.commit(pc)
if not ok then return false, tostring(err) end



local lk2 = get_link()
if lk2 and lk2.invalidate_node_register then pcall(lk2.invalidate_node_register) end
S.registered = false
S.reg_try_at = 0






local rev = 0
if codec and codec.revision then
local okr, rv = pcall(codec.revision, pc.regs or {})
if okr and rv then rev = tonumber(rv) or 0 end
end
return true, nil, rev
end


local function platform_tick()
local lk = get_link()
if not lk then return end
if not lk.is_connected() then
S.plat_conn = false
S.registered = false
return
end
local c = mqttcfg.load()
if not S.plat_conn then
S.plat_conn = true
S.last_pub = 0          -- 连上先发一份, 不用等 60s 闸门
pubsched.changed("prop")
end







if not S.registered then
local codec = get_codec()
if codec then




local ready = lk.node_register_ready and lk.node_register_ready()
if not ready then






local armed = false
local ap = package.loaded["svc/apply"]
if ap and ap.reboot_armed then
local oka, v = pcall(ap.reboot_armed)
armed = (oka and v) or false
end
if armed then

else



local t = (os.time and os.time()) or 0

if t >= 1600000000 and (S.reg_try_at or 0) + 30 <= t then
S.reg_try_at = t
local rows = declared_rows()
local pok, okp, errp = pcall(lk.prepare_node_register, rows,
codec.revision(rows))
if pok and okp and #rows > 0 then
S.reg_ready = true
log.info("iot", "node.register 报文已备好 rows=" .. tostring(#rows))
pcall(function() if cfgstore.drop_cache then cfgstore.drop_cache() end end)
else
local why = pok and tostring(errp) or tostring(okp)
log.warn("iot", "node.register 报文备制失败(30s 后再试): " .. why ..
" rows=" .. tostring(#rows))
end
end
end
else
local okr, errr = lk.publish_node_register(nil, nil)




if not okr and errr == "stale" then
local rows = declared_rows()
local codec2 = get_codec()
if rows and #rows > 0 and codec2 then
log.info("iot", "node.register 时间窗旧了, 现造一份重发 rows=" .. tostring(#rows)
.. " t=" .. tostring(os.time()))
okr, errr = lk.publish_node_register(rows, codec2.revision(rows))
if okr then S.reg_ready = true end
end
end
if okr then
S.registered = true
log.info("iot", "node.register 已发, node=" .. tostring(S.node_key or "") ..
" rows=" .. tostring(lk.node_register_rows and lk.node_register_rows() or 0))
else
log.warn("iot", "node.register 发送失败(下一拍重试): " .. tostring(errr))
end
end
end
end    if S.last_pub == 0 or pubsched.due("prop", c.interval_s) then
platform_publish()
end
end



local function lane_loop()
while S.want_run do
local ln = lane()
if ln == "platform" then
local lk = get_link()
if lk then
if not lk.S.on_apply then lk.S.on_apply = platform_on_apply end
if not lk.is_running() then lk.start() end
while S.want_run and lane() == "platform" do
local ok, err = pcall(platform_tick)
if not ok then
log.warn("iot", "platform tick error: " .. tostring(err))
collectgarbage("collect")
end
if sys then sys.wait(1000) else break end
end
if lane() ~= "platform" then lk.stop() end
elseif sys then
sys.wait(2000)
end
elseif ln == "manual" then

local mn = get_manual()
if mn then
local ok, err = pcall(mn.task_main)
if not ok then
log.warn("iot", "task_main error, restart: " .. tostring(err))
pcall(collector.trim_cache)
local mredo = monmod(false)
if mredo then pcall(mredo.trim_reqs) end
collectgarbage("collect")
end
end
if sys then sys.wait(1000) end
elseif sys then
sys.wait(1000)
end
end
end


local function census()
local cs = collector.stats()
local ms = mon_status()
local ps = pubsched.status()

local fps, push = 0, 0
local prev = S.census_prev
local now = os.clock()
if prev and prev.clock then
local dt = now - prev.clock
if dt > 0 then
fps = math.floor(((cs.frames or 0) - (prev.frames or 0)) / dt)
push = math.floor(((cs.pushed or 0) - (prev.pushed or 0)) / dt)
end
end
S.census_prev = { frames = cs.frames or 0, pushed = cs.pushed or 0, clock = now }










local topoago = -1
if S.topo_sent_at and S.topo_sent_at > 0 then
topoago = math.floor(os.clock() - S.topo_sent_at)
end

local tack = 0
if S.topo_ack_props then
for _ in pairs(S.topo_ack_props) do tack = tack + 1 end
end
log.info("iot", string.format(
"census lua=%.1fKB points=%d frames=%d aliases=%d rows=%d pub=%d/%d meta=%d topo=%d blk=%d fps=%d push=%d gc=%d bfail=%d rc=%d err=%d aerr=%d toposig=%s topoago=%ds tfail=%d tack=%d",
collectgarbage("count"),
cs.points or 0, cs.frames or 0,
ms.hist_aliases or 0, ms.infer_rows or 0,
S.published or 0, S.failed or 0,
(ps.meta and ps.meta.sent) or 0, (ps.topo and ps.topo.sent) or 0,
((ps.prop and ps.prop.blocked) or 0) + ((ps.meta and ps.meta.blocked) or 0),
fps, push, S.gc_trig or 0,



S.build_fail or 0,

S.reclaim_n or 0,



ms.errs or 0, ms.alloc_err or 0,
tostring(S.topo_sig or "nil"), topoago,


S.topo_fail_n or 0,



tack))
end









local function heap_info()
if not rtos or type(rtos.meminfo) ~= "function" then return nil, nil end
local ok, a, b = pcall(rtos.meminfo, "sys")
if not ok or type(a) ~= "number" then return nil, nil end
return a, b
end


























local function lua_kb()
return collectgarbage("count")
end




M._shared = {
S = S,
monmod = monmod,
mon_status = mon_status,
get_mode = get_mode,
lane = lane,
poll_slot = poll_slot,
active_cfg = active_cfg,
reclaim_if_high = reclaim_if_high,
device_id = device_id,
default_client_id = default_client_id,
alias_map = alias_map,
heap_info = heap_info,
census = census,
}


local function reply_config()


if lane() == "platform" then
local lk = get_link()
if lk then lk.request_report() end
return true
end




return true
end
M.reply_config = reply_config





function M.pulling()
return false
end















function M.set_manual(on, mode)
on = on and true or false
if type(mode) ~= "string" then
mode = on and "manual" or "platform"
end
mode = mode:lower()



if mode == "platform" then
S.lane_hint = nil          -- 等 ctrl 把 S.cur 改成 platform 再切腿
S.plat_pending = true      -- pull_start 借此认得出"这是去平台"
elseif mode == "manual" then
S.lane_hint = "manual"     -- 立刻生效, 不用等 S.cur
S.plat_pending = false
else                            -- sniff / idle: 不连平台
S.lane_hint = nil
S.plat_pending = false
end



if manual_mod and manual_mod.destroy_client then manual_mod.destroy_client() end
S.backoff = 1
S.kick_flag = true
if mode == "platform" then

collectgarbage("collect")




local lkp = get_link()




if lkp and ((os.time and os.time()) or 0) < 1600000000 then
log.info("iot", "时钟还没对(2000 年): node.register 留到连上再签")
lkp = nil
end
if lkp and type(lkp.prepare_node_register) == "function" then
local codecp = get_codec()
if codecp then
local rowsp = declared_rows()



local pok, okp, errp = pcall(lkp.prepare_node_register, rowsp,
codecp.revision(rowsp))
if pok and okp then
log.info("iot", "node.register 报文已备好 rows=" .. tostring(#rowsp))


pcall(function() if cfgstore.drop_cache then cfgstore.drop_cache() end end)
else
local why = pok and tostring(errp) or tostring(okp)
log.warn("iot", "node.register 报文备制失败(连上后再试): " .. why ..
" rows=" .. tostring(#rowsp))
end
end
end
else

local lk = get_link()
if lk then lk.stop() end
end
log.info("iot", "lane -> " .. mode)
return true
end

function M.pull_start()




if S.plat_pending or lane() == "platform" then
local lk = get_link()
if not lk then return false, "vkboxlite_link 不可用" end


if not lk.S.on_apply then lk.S.on_apply = platform_on_apply end


if _G.vkbox_free_cmd then pcall(_G.vkbox_free_cmd, "platform") end
lk.start()
lk.request_report()
S.pull.state = "done"
S.pull.msg = "platform 档: 等待平台下发"
S.pull.result = nil
return true
end





S.pull.state = "done"
S.pull.msg = "该档不拉平台配置"
return false, "该档不拉平台配置(旧协议已退役)"
end

function M.pull_status()
if lane() == "platform" then
local lk = get_link()
local st = lk and lk.status() or {}
return {
state = st.connected and "done" or "connecting",
msg = st.connected and "已连接平台，等待下发" or "连接平台中",
src = "platform",
replied = st.applied or 0,
push_n = st.applied or 0,
mqtt = { pub = st.host, sub = st.port },
}
end


return {
state = "idle",
msg = "该档不连平台",
src = "none",
replied = 0,
push_n = 0,
}
end







function M.hello()
if lane() == "platform" then

local lk = get_link()
if not lk then return false, "vkboxlite_link 不可用" end
local c = active_cfg()



local rows = declared_rows()
local codec = get_codec()
local rev = codec and codec.revision(rows) or ""
local ok, err = lk.publish_node_register(rows, rev)
lk.request_report()
return ok, err
end
local mn = get_manual()
if mn then return mn.hello() end
return false, "manual 模块未加载"
end


M._test_split_points = function(pts, chunk)
local mn = get_manual()
return mn and mn._test_split_points(pts, chunk) or nil
end


function M.init()
collector.on_update(function()





S.dirty = true
pubsched.changed("prop")
end)
return true
end

function M.start()
if S.want_run then
log.warn("iot", "already started")
return false
end
reset_state()
S.want_run = true


if lane() == "platform" then
local lk0 = get_link()
if lk0 then lk0.S.on_apply = platform_on_apply end
end
if sys then


sys.taskInit(lane_loop)
end
log.info("iot", "started")
return true
end

function M.is_running() return S.want_run end



function M.is_connected()
if lane() == "platform" then
local lk = get_link()
return lk and lk.is_connected() or false
end
local mn = get_manual()
return mn and mn.is_connected() or false
end

function M.report_now()
if lane() == "platform" then return platform_publish() end
local mn = get_manual()
return mn and mn.publish() or false, "manual 模块未加载"
end

function M.kick()
if lane() == "platform" then
local lk = get_link()
if lk then lk.kick() end
return
end
local mn = get_manual()
if mn then mn.kick() end
end






function M.hold(on)
on = on and true or false
if S.hold == on then return end
S.hold = on
if lane() == "platform" then
local lk = get_link()
if lk then
if on then lk.stop() else lk.start() end
end
log.info("iot", "hold=" .. tostring(on))
return
end
local mn = get_manual()
if mn then mn.hold(on) end
end

function M.apply_cfg(c)
local ok, err = mqttcfg.save(c)
if not ok then return false, err end
M.kick()
return true
end

function M.status()
local c = mqttcfg.load()


local prof = mqttcfg.profile(device_id())
local s = {
want_run = S.want_run,
connected = S.connected,
subscribed = S.subscribed,
device_id = S.device_id,
client_id = S.client_id or (c.client_id ~= "" and c.client_id or default_client_id(device_id())),
user = S.user or ((prof and prof.user ~= "" and prof.user) or device_id()),






pub = (S.pub and S.pub ~= "") and S.pub or (prof and prof.pub),
sub = (S.sub and S.sub ~= "") and S.sub or (prof and prof.sub),



pub_topics = prof and prof.pub_topics,










sub_list = (manual_mod and manual_mod.build_subs) and manual_mod.build_subs() or {},
keep_session = c.keep_session,
manual_on = c.manual_on,
host = c.host,
port = c.port,
interval_s = c.interval_s,
qos = c.qos,
published = S.published,
failed = S.failed,
replied = S.replied,
subs = S.subs,
backoff = S.backoff,
dirty = S.dirty,







pub_sched = pubsched.status(),
last_pub = S.last_pub,
last_err = S.last_err,
reject_reason = S.reject_reason,




push_n = S.push_n,
push_seen = S.pull.seen,
push_err = S.push_err,
autosaved = S.autosaved,
autosave_at = S.autosave_at,
autosave_regs = S.autosave_regs,
sn = _G.get_device_sn and tostring(_G.get_device_sn()) or nil,
heap = (function() local a, b = heap_info(); return { total = a, used = b } end)(),





lua_kb = lua_kb(),
}
if lane() == "platform" then
local lk = get_link()
local st = lk and lk.status() or {}
local ver = tostring(st.credVer or 1)
s.protocol = "$vkbox/v1"
s.connected = st.connected or false
s.subscribed = st.subscribed or false
s.paired = st.paired
s.binding_id = st.bindingId
s.node_key = st.nodeKey
s.platform_rev = st.revision
s.platform_applied = st.appliedVersion
s.platform = st
s.manual_on = false
s.connected = st.connected or false
if st.host then s.host = st.host end
if st.port then s.port = st.port end
if st.bindingId then
s.pub = "$vkbox/v1/b/" .. st.bindingId .. "/c/" .. ver ..
"/telemetry/" .. tostring(st.nodeKey or "")
s.sub = "$vkbox/v1/b/" .. st.bindingId .. "/c/" .. ver .. "/command"
s.pub_topics = { s.pub }
s.sub_list = { s.sub }
end
if st.last_err then s.last_err = st.last_err end
end
return s
end

reset_state()

return M
