local util = require "util"
local cfg = require "core/config"
local log = util.log()

local sys = util.get("sys")
local json = util.try("json")
local mqtt = util.try("mqtt")
local rtos = util.try("rtos")
local mobile = util.try("mobile")
local socket = util.try("socket")




for _, lib in ipairs({"sys", "socket", "mobile", "json", "bit", "zbuff", "pack"}) do
local m = util.try(lib)
if m and _G[lib] == nil then _G[lib] = m end
end



local lbsLoc2 = util.try("lbsLoc2")
if lbsLoc2 then
log.info("iot", "lbs lib: loaded, version=", lbsLoc2.version and lbsLoc2.version() or "?")
else

local ok, err = pcall(require, "lbsLoc2")
log.info("iot", "lbs lib: MISSING, require:", ok, err)
end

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

local MqttUtil = require "util/mqtt_util"






local U4_CHUNK_PTS = 16
local U4_WHOLE_MAX = 64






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
S = {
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

local function get_topic()
local did = device_id()
if not did or did == "" then return nil end
return string.format(cfg.PLATFORM_GET_TOPIC, did)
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





local function pub(topic, body, qos)
if not S.client or not S.connected then return false, "未连接" end






local ok, result = pcall(S.client.publish, S.client, topic, body, qos or 1)
if not ok then return false, tostring(result) end
if result == false then return false, "mqtt publish returned false" end
return true
end


local function cur_did()
local d = S.device_id or device_id()
return (d and d ~= "") and d or nil
end




local function items_json(list, ts)
local out = {}
for _, it in ipairs(list) do
local v = MqttUtil.jnum(it.value) or "null"
out[#out + 1] = ts
and string.format('{"id":%s,"value":%s,"ts":%s}', MqttUtil.jstr(it.id or "unknown"), v, ts)
or string.format('{"id":%s,"value":%s}', MqttUtil.jstr(it.id or "unknown"), v)
end
return "[" .. table.concat(out, ",") .. "]"
end




local function net_registered(csq)
return not (type(csq) == "number" and csq == 0)
end




local function split_points(pts, chunk)
local out = {}
local n = #pts
if n == 0 then return out end
chunk = chunk or U4_CHUNK_PTS
if chunk < 1 then chunk = 1 end
local i = 1
while i <= n do
local last = math.min(i + chunk - 1, n)
local part = {}
for j = i, last do part[#part + 1] = pts[j] end
out[#out + 1] = part
i = last + 1
end
return out
end

M._test_split_points = split_points

















local U4_BUF_SIZE = 64     -- U4 分包上限
local SLAVE_BUF_SIZE = 4   -- 最多 4 个从机

local SHARED_BUF = {

u4_items = {},        -- 64 槽（U4 分包）
u4_by_slave = {},     -- 4 槽（从机分组）
}


for i = 1, U4_BUF_SIZE do
SHARED_BUF.u4_items[i] = nil
end
for i = 1, SLAVE_BUF_SIZE do
SHARED_BUF.u4_by_slave[i] = nil
end

local function build_items()



pcall(collector.trim_cache)
local mon = monmod(false)          -- sniff 没跑过就没有"最近请求"要清
if mon then pcall(mon.trim_reqs) end
collectgarbage("collect")
collectgarbage("collect")


local c = active_cfg()
local amap = alias_map(c)
local cfg_slave = c and c.slave or nil








local sniff_mode = get_mode() == "sniff"
local allowed
if not sniff_mode and c and c.regs then
allowed = {}
for _, r in ipairs(c.regs) do allowed[r.name] = true end
end
local by_slave, order = {}, {}

local smap = cfgstore.alias_map()





local ack = sniff_mode and S.topo_ack_props or nil
if sniff_mode and not ack then

return {}
end
for k, d in pairs(collector.get_all_latest()) do
local vs = MqttUtil.jnum(d.value)
if vs then


local slave
if sniff_mode then
local infer_data = mon and mon.infer and mon.infer()
slave = (infer_data and infer_data.slave) or 1
else
slave = cfg_slave
end
if slave and (sniff_mode or allowed == nil or allowed[k]) then

local sa = smap[k]
local pid = (sa and sa.id ~= "" and sa.id) or k




if not ack or ack[pid] then
if not by_slave[slave] then
by_slave[slave] = {}
order[#order + 1] = slave
end
local pname = (sa and sa.name ~= "" and sa.name)
or (sa and sa.id ~= "" and sa.id)
or amap[k] or k
by_slave[slave][#by_slave[slave] + 1] =
string.format('{"id":%s,"name":%s,"value":%s,"ts":%s}',
MqttUtil.jstr(pid), MqttUtil.jstr(pname), vs, MqttUtil.ms_of(d.ts))
end
end
end
end
table.sort(order)

local items = SHARED_BUF.u4_items
for i = 1, #items do items[i] = nil end
for n, slave in ipairs(order) do
local pts = by_slave[slave]

if #pts > U4_WHOLE_MAX then
local chunks = 0
for _, part in ipairs(split_points(pts, U4_CHUNK_PTS)) do
local cok, cbody = pcall(function()
return "[" .. table.concat(part, ",") .. "]"
end)
if cok then
items[#items + 1] = { idx = n, slave = slave, body = cbody }
chunks = chunks + 1
end
end
log.info("iot", "u4 split " .. #pts .. " points into " .. chunks .. " chunks (>64)")
else






local ok, body = pcall(function()
return "[" .. table.concat(pts, ",") .. "]"
end)
if ok then
items[#items + 1] = { idx = n, slave = slave, body = body }
else
local chunks = 0
for _, part in ipairs(split_points(pts, U4_CHUNK_PTS)) do
local cok, cbody = pcall(function()
return "[" .. table.concat(part, ",") .. "]"
end)
if cok then
items[#items + 1] = { idx = n, slave = slave, body = cbody }
chunks = chunks + 1
end
end
S.build_fail = (S.build_fail or 0) + 1
log.warn("iot", "u4 body alloc failed, split " .. #pts .. " points into "
.. chunks .. " chunks")
end
end
end
return items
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
collectgarbage("collect")
collectgarbage("collect")
local codec = get_codec()
if not codec then return false, "vkboxlite 编解码不可用" end
local base = cfgstore.load_pull() or cfgstore.load_poll() or {}
local pc = codec.to_poll(parsed, base)
local okcmd, cmdmod = pcall(require, "svc/cmd")
if not okcmd or not cmdmod or not cmdmod.commit_config then
return false, "svc/cmd 不可用: " .. tostring(cmdmod)
end
local ok, err = cmdmod.commit_config(pc)
if not ok then return false, tostring(err) end


local rev = tonumber(parsed.baseRevision) or 0
return true, nil, rev
end


local function platform_tick()
local lk = get_link()
if not lk then return end
if not lk.is_connected() then
S.plat_conn = false
return
end
local c = mqttcfg.load()
if not S.plat_conn then
S.plat_conn = true
S.last_pub = 0          -- 连上先发一份, 不用等 60s 闸门
pubsched.changed("prop")
end
if S.last_pub == 0 or pubsched.due("prop", c.interval_s) then
platform_publish()
end
end



local task_main   -- 前向声明: 真正实现在下面(老 manual 逻辑)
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
local ok, err = pcall(task_main)
if not ok then
log.warn("iot", "task_main error, restart: " .. tostring(err))
pcall(collector.trim_cache)
local mredo = monmod(false)
if mredo then pcall(mredo.trim_reqs) end
collectgarbage("collect")
end
if sys then sys.wait(1000) end
elseif sys then
sys.wait(1000)
end
end
end



local function pub_blocked()
if get_mode() ~= "sniff" then return false end
local st = mon_status()
if st.detecting then return true end
local d = st.detected
if not d or d.baud == nil then return true end
if d.fallback then return true end
return false
end







local function publish()
if not S.client or not S.connected then return false end

if pub_blocked() then return false end


if get_mode() == "idle" then return false end




reclaim_if_high()
local ok, items = pcall(build_items)
if not ok then
S.build_fail = (S.build_fail or 0) + 1
log.warn("iot", "build_items failed, skip publish: " .. tostring(items))
return false
end
if #items == 0 then return false end
local base = S.pub or ""
if base == "" then return false end


local mc = mqttcfg.load()
local manual = mc.manual_on
local qos = mc.qos
local any = false
for _, it in ipairs(items) do
local topic = manual and base or (base .. "-" .. it.idx)



local ok, result = pcall(S.client.publish, S.client, topic, it.body, qos)
if ok and result ~= false then
S.published = S.published + 1
any = true
else
S.failed = S.failed + 1
local reason = ok and "mqtt publish returned false" or tostring(result)
log.warn("iot", string.format("publish fail sub %d (slave %d): %s",
it.idx, it.slave, reason))
end



collectgarbage("collect")
end
if any then

pubsched.sent("prop")
S.dirty = false
S.last_pub = os.time()
end
return any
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





local function fw_num()
local v = _G.VERSION or ""
local a, b, c = v:match("^(%d+)%.(%d+)%.(%d+)")
if not a then return 0 end
return tonumber(a) * 10000 + tonumber(b) * 100 + tonumber(c)
end







local function send_meta()
local did = cur_did()
if not did then return false, "无 SN" end

if pub_blocked() then return false, "识别未完成" end
local csq = MqttUtil.mcall(mobile, "csq")
if type(csq) ~= "number" then csq = nil end
local p = {}


p[#p + 1] = string.format('"sn":%s', MqttUtil.jstr(did))
p[#p + 1] = string.format('"deviceSn":%s', MqttUtil.jstr(did))
p[#p + 1] = string.format('"imei":%s', MqttUtil.jstr(MqttUtil.imei(mobile)))
p[#p + 1] = string.format('"iccid":%s', MqttUtil.jstr(tostring(MqttUtil.mcall(mobile, "iccid") or "")))
p[#p + 1] = string.format('"fw":%s', MqttUtil.jstr("v" .. (_G.VERSION or "0.0.0")))
p[#p + 1] = string.format('"firmwareVersion":%d', fw_num())
p[#p + 1] = string.format('"hw":%s', MqttUtil.jstr(cfg.PLATFORM_MODEL))
p[#p + 1] = string.format('"capabilities":[%s]', '"modbus","mqtt"')

local mode = get_mode()
if mode == "manual" or mode == "platform" then
p[#p + 1] = string.format('"deviceName":%s', MqttUtil.jstr(""))
else
p[#p + 1] = string.format('"deviceName":%s', MqttUtil.jstr("VKBOXLite-" .. did))
end
p[#p + 1] = string.format('"serialNumber":%s', MqttUtil.jstr(did))
if csq then p[#p + 1] = string.format('"csq":%d', csq) end
p[#p + 1] = string.format('"netRegister":%s', tostring(net_registered(csq)))
p[#p + 1] = string.format('"networkAddress":%s', MqttUtil.jstr(mqttcfg.load().host))
p[#p + 1] = string.format('"isShadow":0')
p[#p + 1] = string.format('"summary":%s', MqttUtil.jstr("VKBoxLite Bootstrap"))

p[#p + 1] = '"deviceType":3'
p[#p + 1] = '"locationWay":' .. (S.lbs and "2" or "0")


if S.lbs then
p[#p + 1] = string.format('"latitude":%.6f', S.lbs.lat)
p[#p + 1] = string.format('"longitude":%.6f', S.lbs.lng)
end








p[#p + 1] = string.format('"ts":%s', MqttUtil.ms_of(os.time()))
return pub(string.format(cfg.PLATFORM_INFO_TOPIC, did), "{" .. table.concat(p, ",") .. "}", 1)
end

local function meta_sig()
local lbs_lat = S.lbs and S.lbs.lat or 0
local lbs_lng = S.lbs and S.lbs.lng or 0
return string.format("%s|%s|%s|%.6f|%.6f", MqttUtil.imei(mobile),
tostring(MqttUtil.mcall(mobile, "iccid") or ""),
tostring(mqttcfg.load().host or ""), lbs_lat, lbs_lng)
end





local function lbs_request()
if not lbsLoc2 or not mobile then return nil end

pcall(mobile.reqCellInfo, 15)
if sys and type(sys.waitUntil) == "function" then
sys.waitUntil("CELL_INFO_UPDATE", 3000)
end
local ok, r1, r2 = pcall(lbsLoc2.request, 5000)
if not ok then log.warn("iot", "lbs request err:", r1); return nil end
if r1 == nil or r2 == nil then return nil end
local lat, lng = tonumber(r1), tonumber(r2)
if type(lat) ~= "number" or type(lng) ~= "number" then return nil end
log.info("iot", "lbs got:", lat, lng)
return { lat = lat, lng = lng }
end









local EVENT_THRESHOLD = { ram = 85, cpu = 90, disk = 90 }



local function disk_used_pct()
if not rtos or type(rtos.fsinfo) ~= "function" then return nil end
local ok, total, used = pcall(rtos.fsinfo, "/")
if not ok or type(total) ~= "number" or total <= 0 then return nil end
return math.floor(used * 1000 / total) / 10
end


local function send_event(subtype, value, threshold)
local did = cur_did()
if not did then return false end
local body = string.format(
'{"sn":%s,"type":"resource_alarm","subtype":%s,'
.. '"level":"warn","value":%s,"threshold":%s,"ts":%d}',
MqttUtil.jstr(did), MqttUtil.jstr(subtype),
tostring(value), tostring(threshold), os.time())
return pub(string.format(cfg.PLATFORM_EVENT_TOPIC, did), body, 1)
end




local function check_event_threshold(ram_pct, cpu_pct)
S.event_state = S.event_state or { ram = false, cpu = false, disk = false }
S.event_at = S.event_at or 0
local now = os.time()
if (now - S.event_at) < 30 then return end
local disk = disk_used_pct()
local resources = {
ram  = { value = ram_pct, threshold = EVENT_THRESHOLD.ram },
cpu  = { value = cpu_pct, threshold = EVENT_THRESHOLD.cpu },
}
if disk then
resources.disk = { value = disk, threshold = EVENT_THRESHOLD.disk }
end
for sub, r in pairs(resources) do
local crossed = r.value >= r.threshold
if crossed and not S.event_state[sub] then
send_event(sub, r.value, r.threshold)
S.event_state[sub] = true
S.event_at = now
elseif not crossed and S.event_state[sub] then
S.event_state[sub] = false
end
end
end

local function send_gw_res()
local did = cur_did()
if not did then return false end



if pub_blocked() then return false end
local total, used = heap_info()
local ts = MqttUtil.ms_of(os.time())
local ram = 0
if total and total > 0 then
ram = math.floor(used * 1000 / total) / 10
end
local cpu = 0
if S.busy_s and S.span_s and S.span_s > 0 then
cpu = math.min(100, math.max(0, math.floor(S.busy_s * 1000 / S.span_s) / 10))
end
local ok = pub(string.format(cfg.PLATFORM_RES_TOPIC, did),
items_json({
{ id = "ram_percent", value = ram },
{ id = "uptime_sec", value = math.floor(os.clock()) },
{ id = "cpu_percent", value = cpu },
{ id = "IMEI", value = MqttUtil.imei(mobile) },
{ id = "ICCID", value = tostring(MqttUtil.mcall(mobile, "iccid") or "") },
}, ts), 1)

S.res_at = os.time()
if not ok then return false end


S.busy_s, S.span_s = 0, 0

check_event_threshold(ram, cpu)
return true
end















local function build_subs()
local subs = {}
local function add(t)
if not t or t == "" then return end
for _, x in ipairs(subs) do
if x == t then return end
end
subs[#subs + 1] = t
end
if get_mode() == "idle" then return subs end
add(S.sub)
return subs
end

local function should_pub_meta()
local m = get_mode()
if m == "idle" then return false end
return true
end



local function destroy_client()
if S.client then

pcall(function() S.client:autoreconn(false) end)
pcall(function() S.client:disconnect() end)
pcall(function() S.client:close() end)
S.client = nil
end
S.connected = false
S.subscribed = false
collectgarbage("collect")
end

local function on_mqtt(cli, event, data, payload)
if event == "conack" then
S.connected = true
S.backoff = 1
S.reject_reason = nil


pubsched.reset()




S.hello_at = 0



S.meta_sig = nil
local subs = build_subs()
S.subs = subs
S.subscribed = false

local qos = mqttcfg.load().qos
for _, t in ipairs(subs) do
local sok, serr = pcall(function() cli:subscribe(t, qos) end)

if not sok then log.warn("iot", "subscribe fail:", t, tostring(serr)) end
S.subscribed = S.subscribed or sok
end
log.info("iot", string.format("conack ok, subscribed=%s, topics=[%s]",
tostring(S.subscribed), table.concat(subs, " ")))
elseif event == "recv" then




S.rx_frames = (S.rx_frames or 0) + 1
S.rx_last_topic = tostring(data)
elseif event == "disconnect" or event == "error" then
S.connected = false
S.subscribed = false















if event == "error" then
local d = tostring(data)
if d == "conack" or not S.reject_reason then
if d == "conack" then
S.reject_reason = "平台拒绝连接(CONACK 0x05 未授权), 检查地址/端口或补用户密码/凭证密码"
else
S.reject_reason = "连不上服务器(" .. d .. "): 域名解析不到或端口不通, 核对 host 拼写"
end
end





destroy_client()
end
log.warn("iot", event, tostring(data))
end
end



local function net_ready()













if not mobile then return true end
local csq = MqttUtil.mcall(mobile, "csq")
if type(csq) ~= "number" then return false end
if csq == 99 then return false end
return net_registered(csq)
end

local function try_connect()
if not mqtt then return false, "mqtt 库不可用(需 sysplus/mqtt 组件)" end
if type(mqtt.create) ~= "function" then return false, "mqtt.create 不可用" end
local c = mqttcfg.load()
local did = device_id()

if not did or did == "" then return false, "no sn" end
S.device_id = did



local prof, terr = mqttcfg.profile(did)
if not prof then return false, terr end
S.pub, S.sub = prof.pub, prof.sub



local cid = c.client_id ~= "" and c.client_id or default_client_id(did)
S.client_id = cid
local user = prof.user ~= "" and prof.user or did
S.user = user

collectgarbage("collect")
local h1, h2 = heap_info()
log.info("iot", "create mqtt", c.host, c.port, "heap total=" .. tostring(h1) .. " used=" .. tostring(h2))


log.info("iot", string.format("connect: host=%s port=%d ssl=%s clientId=%s user=%s clean=%s",
c.host, c.port, tostring(c.ssl), cid, user, tostring(not c.keep_session)))
local okc, cli = pcall(mqtt.create, nil, c.host, c.port, c.ssl)
if not okc or not cli then return false, "mqtt.create 失败: " .. tostring(cli) end
S.client = cli





pcall(function() cli:auth(cid, user,
prof.pass ~= "" and prof.pass or nil, not c.keep_session) end)
pcall(function() cli:keepalive(60) end)
pcall(function() cli:autoreconn(false) end)
local okon, eon = pcall(cli.on, cli, on_mqtt)
if not okon then
destroy_client()
return false, "on 失败: " .. tostring(eon)
end
local ok, e = pcall(cli.connect, cli)
if not ok or not e then
destroy_client()
return false, "connect 失败: " .. tostring(e)
end



local waited = 0
while waited < 15000 do
if S.connected then return true end
if not S.client then break end
if sys then sys.wait(100) end
waited = waited + 100
end
if not S.connected then
destroy_client()

return false, S.reject_reason or "conack timeout"
end
return true
end

local function wait_kickable(ms)
local waited = 0
while waited < ms do
if not S.want_run then return end
if S.kick_flag then S.kick_flag = false; return end
if sys then sys.wait(200) end
waited = waited + 200
end
end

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
destroy_client()
S.backoff = 1
S.kick_flag = true
if mode == "platform" then

collectgarbage("collect")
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







local function send_hello()
if not S.client or not S.connected then return false, "未连接" end
local did = device_id()
if not did or did == "" then return false, "无 SN" end


local topic = string.format(cfg.PLATFORM_HELLO_TOPIC, did)









local m = get_mode()

local onboard = m == "sniff" and "sniff" or (m == "platform" or m == "pollpull") and "platform" or "manual"


local dv = MqttUtil.imei(mobile)
if dv == "" then dv = "unknown" end




local hello_nodes = nil
local body_parts = {
'{"vendor":', MqttUtil.jstr(cfg.PLATFORM_VENDOR),
',"model":', MqttUtil.jstr(cfg.PLATFORM_MODEL),
',"fwVersion":', MqttUtil.jstr(_G.VERSION or "0.0.0"),
',"deviceId":', MqttUtil.jstr(dv),
',"topicFormat":', MqttUtil.jstr("v3"),
',"onboardingMode":', MqttUtil.jstr(onboard),
}

if hello_nodes then
body_parts[#body_parts + 1] = ',"nodes":['
for i = 1, #hello_nodes do
body_parts[#body_parts + 1] = hello_nodes[i]
end
body_parts[#body_parts + 1] = ']'
end
body_parts[#body_parts + 1] = '}'
local body = table.concat(body_parts)
log.info("iot", string.format("hello topic=%s sn=%s imei=%s mode=%s body=%s",
topic, did, MqttUtil.imei(mobile), onboard, body))
local ok, err = pub(topic, body, 1)
if not ok then return false, err end



S.hello_at = os.time()




return true, onboard
end






function M.hello()
if lane() == "platform" then

local lk = get_link()
if not lk then return false, "vkboxlite_link 不可用" end
local c = active_cfg()
local rows = c and c.regs or {}
local codec = get_codec()
local rev = codec and codec.revision(rows) or ""
local ok, err = lk.publish_node_register(rows, rev)
lk.request_report()
return ok, err
end
if not S.client or not S.connected then return false, "未连接" end
return send_hello()
end

local function subs_same(a, b)
if not a or not b or #a ~= #b then return false end
for i = 1, #a do
if a[i] ~= b[i] then return false end
end
return true
end

local function refresh_subs()
if not S.client or not S.connected then return end
local want = build_subs()
if subs_same(want, S.subs) then return end


S.subs = want
destroy_client()
M.kick()
log.info("iot", "subs changed by mode, reconnect: [" .. table.concat(want, " ") .. "]")
end

function task_main()
S.want_run = true
while S.want_run and lane() == "manual" do










local miw = monmod(false)      -- 没开 sniff 就没有推断表要推, 不为此加载
if miw and miw.infer_watch() and miw.take_infer_dirty() then
local push = _G.cmd_push_infer
if push then pcall(push) end
end
if not S.connected then
if S.hold then



wait_kickable(500)
elseif net_ready() then
S.noready = 0        -- 能连了: 把"没网"的退避计数清零
local ok, err = try_connect()
if not ok then
if err == "no sn" then
log.warn("iot", "no sn, skip")
if sys then sys.wait(10000) end
else
local is_oom = type(err) == "string" and err:lower():find("memory") ~= nil
local wait_s = is_oom and 30 or S.backoff
if is_oom then




collector.trim_cache()
local moom = monmod(false)
if moom then moom.trim_reqs() end
collectgarbage("collect")
local h1, h2 = heap_info()
log.warn("iot", "oom, trim+gc done, heap total=" .. tostring(h1) .. " used=" .. tostring(h2))
else
S.backoff = math.min(S.backoff * 2, 60)
end
S.last_err = err
wait_kickable(wait_s * 1000)
end
end
else






local tries = (S.noready or 0) + 1
S.noready = math.min(tries, 6)
wait_kickable(math.min(10 * 2 ^ (tries - 1), 300) * 1000)
end
else



local t0 = os.clock()



























if (os.clock() - (S.gc_at or -1e9)) >= 10 then
local kb = collectgarbage("count")
if kb > 160 then
collectgarbage("collect")
S.gc_at = os.clock()
S.gc_trig = (S.gc_trig or 0) + 1
end
end



if (os.clock() - (S.trim_at or -1e9)) >= 15 then
pcall(collector.trim_cache)
local mtrim = monmod(false)
if mtrim then pcall(mtrim.trim_reqs) end
collectgarbage("collect")
collectgarbage("collect")
S.trim_at = os.clock()
local h1, h2 = heap_info()
log.info("iot", "periodic trim+gc, heap total=" .. tostring(h1) .. " used=" .. tostring(h2))
end
refresh_subs()
local c = mqttcfg.load()
local pub_meta = should_pub_meta()
















if pubsched.due("prop", c.interval_s) then publish() end


S.busy_s = (S.busy_s or 0) + (os.clock() - t0)
S.span_s = (S.span_s or 0) + (os.clock() - t0) + 1.0








if pub_meta then
local msig = meta_sig()




if msig and msig ~= S.meta_sig then pubsched.changed("meta") end
if pubsched.due("meta", c.interval_s) then
local ok, e = send_meta()
if ok then
S.meta_sig = msig
S.meta_at = os.time()
pubsched.sent("meta")
log.info("iot", "gw meta posted: " .. (msig or "due " .. c.interval_s))
else
log.info("iot", "gw meta skip: " .. tostring(e))
end
end
end

if pub_meta and (os.time() - (S.res_at or 0)) >= c.interval_s then
send_gw_res()
end


if (os.clock() - (S.census_at or -1e9)) >= 30 then
S.census_at = os.clock()
local cok, cerr = pcall(census)
if not cok then log.warn("iot", "census failed: " .. tostring(cerr)) end
end
if sys then sys.wait(1000) end



if lbsLoc2 and (os.time() - (S.lbs_at or 0)) >= 1800 then
local r = lbs_request()
S.lbs_at = os.time()
if r then S.lbs = r end
end







end
end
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
return S.connected == true
end

function M.report_now()
if lane() == "platform" then return platform_publish() end
return publish()
end

function M.kick()
if lane() == "platform" then
local lk = get_link()
if lk then lk.kick() end
return
end
destroy_client()
S.backoff = 1
S.kick_flag = true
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
if on then







destroy_client()
else

S.backoff = 1
S.kick_flag = true
end
log.info("iot", "hold=" .. tostring(on))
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







sub_list = build_subs(),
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
