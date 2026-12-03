local util = require "util"
local cfg = require "core/config"
local log = util.log()

local sys = util.get("sys")
local json = util.try("json")
local mqtt = util.try("mqtt")
local rtos = util.try("rtos")
local mobile = util.try("mobile")
local socket = util.try("socket")
-- 兼容老固件: lbsLoc2.lua 文件加载时会自动启动 sys.taskInit (line 124-136),
-- 直接用全局 _G.sys. base 24.10 bsp V2002 上 _G.sys 未自动注入 → sys=nil 崩
-- (lbsLoc2.lua:148 'attempt to index a nil value (field "sys")'). 在这里强制
-- 把 sys / socket / mobile 注册到 _G, 让 lbsLoc2 自带的协程能跑
for _, lib in ipairs({"sys", "socket", "mobile", "json", "bit", "zbuff", "pack"}) do
    local m = util.try(lib)
    if m and _G[lib] == nil then _G[lib] = m end
end
-- lbsLoc2 = 合宙免费 LBS 基站定位, 默认扩展库, 单基站 1.5km 精度,
-- 频率被卡死(官方口径 4h-2min), 工程上 30min 一次足够.
-- 取不到就 nil, 整段 LBS 流程直接跳过
local lbsLoc2 = util.try("lbsLoc2")
if lbsLoc2 then
    log.info("iot", "lbs lib: loaded, version=", lbsLoc2.version and lbsLoc2.version() or "?")
else
    -- 区分"库没烧录" vs "库坏了": require 失败的错误消息能告诉我们
    local ok, err = pcall(require, "lbsLoc2")
    log.info("iot", "lbs lib: MISSING, require:", ok, err)
end

local mqttcfg = require "iot/mqttcfg"
local pubsched = require "iot/pubsched"   -- 12-fix-4: 统一上报调度(节奏都在那管)
local collector = require "data/collector"
local cfgstore = require "cfg"

-- ⚠️ 2026-12: 新平台协议($vkbox/v1)接入层。惰性加载 —— manual 档一个字节都不占。
--   platform 档的连接参数来自 fskv 的 vb_bind(W:BIND 写入), 不再读 mqttcfg:
--   manual 连用户自己的 broker, platform 连平台, 两套凭证互不覆盖。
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
-- ⚠️ 2026-11-19: bus/mon 改成惰性 require(同 pullcfg / bus/poll 的思路)。
--   嗅探模块 23.3KB 源码, 实测加载进 Lua 堆约 23KB。manual/platform 档只在
--   "实时刷推断表"这类嗅探专用路径上碰它, 顶层 require 等于让这两个档白背
--   23KB —— 60 点配置存不进的直接原因就是这 23KB。
--   判据: 没加载过 => 一定没在嗅探/识别; 只问一句用 monmod(false), 绝不加载。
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

-- 没加载 mon 时用的空壳(status 字段名跟 mon.status() 一致)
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


-- ⚠️ 12-fix-7 (2026-10-28): U4 降级分包的每包点数。
--   整包(77 个点 ≈ 6KB)拼不出来时(碎片化), 按这个数拆成 ~2KB 的小包,
--   同一个 topic 分几条发。2KB 在碎片池里比 6KB 好找得多。
-- 2026-11-03: 16 点/包 (~1KB 连续块), 整包上限 64 点(超过直接拆)
local U4_CHUNK_PTS = 16
local U4_WHOLE_MAX = 64

-- ⚠️ 12-fix-7: 大块分配前的水位线。超过它就先回收一次再拼大字符串。
--   现场实测: 水位 222KB 时 6KB(甚至 1.2KB)的连续块就申请不到了;
--   12-fix-5 那条保险丝的阈值是 240KB —— 比失效点还高, 等于没设防。
--   这里定 200KB: 低于现场观察到的 222KB 失效水位, 又高于 idle 基线(~190KB),
--   所以正常 sniff 基本不触发, 真要拼大包时一定触发。
local BIG_ALLOC_KB = 200

-- 轮询引擎：拉取成功后自动落盘要能就地重启/热更轮询任务。
-- 惰性 require（用时才取）而不是顶层，避免 main.lua 的初始化顺序
-- 把 uart 还没 setup 的 poll 提前拖起来
local poll
local function get_poll()
    if not poll then
        local ok, p = pcall(require, "bus/poll")
        poll = ok and p or false
    end
    return poll or nil
end

-- 当前运行模式(idle/poll/pollpoll/sniff)。问 ctrl 要, 和 poll_slot() 一样
-- 走惰性 require: 依赖图已确认无环(全工程没有任何文件 require 'iot/iot'),
-- 但顶层 require 会把 iot 的加载时机提前到 main.lua 初始化序列里, 保持
-- 惰性最稳。拿不到就当 idle -- 宁可少订也不能给未接任务的状态乱订
-- ⚠️ 上面那行注释里的 'iot/iot' 用单引号: dep_graph.py 认的是双引号,
--   双引号会被当成真的 require, 把 iot.lua 判成自依赖的循环依赖。
local ctrl_mod
local function get_mode()
    if ctrl_mod == nil then
        local ok, p = pcall(require, "bus/ctrl")
        ctrl_mod = ok and p or false
    end
    return (ctrl_mod and ctrl_mod.get_mode()) or "idle"
end

-- 当前轮询引擎用的是哪个配置槽("poll"=手动/manual / "pull"=拉取/pollpull)。
-- 平台推送落地时据此决定要不要立即生效: 跑手动档就只存 ds_pull 备着，
-- 不许把手配的寄存器表顶掉。问 poll 而不是问 ctrl 是为了不引入
-- ctrl -> mon/poll -> iot 这条环
local function poll_slot()
    -- 37-fix: 改用 get_mode() (ctrl 记下的 S.cur) 而不是 p.cur_slot().
    --   切 platform 档时 ctrl.switch_mode 会调 poll.stop() (36-fix 后 stop
    --   清空 regs/lastCfg, 但不重置 curSlot), ds_pull 空时又不起 poll,
    --   curSlot 残留 "poll" 默认值. 这种状态下 auto_apply 走 if poll_slot()
    --   == "pull" 判断, 看到的是 "poll" 就跳过 apply_cfg, 导致 poll.regs
    --   永远空, R:REG 返回 {} (用户实测: 拉取到了 4 条, ds_pull 有, R:REG 没).
    --   改用 ctrl 记下的 mode: platform -> "pull", manual -> "poll", 其它 nil.
    --   poll.cur_slot() 只表示 poll 模块当前在跑哪个槽, 不等价于"用户想用哪槽"
    local m = get_mode()
    if m == "platform" then return "pull"
    elseif m == "manual" then return "poll"
    else return nil end
end

-- 当前在用的那份轮询配置: 拉取档读 ds_pull, 其余读 ds_poll。
-- ⚠️ 不能写死 load_poll: 平台是按 ds_pull 里的寄存器表下发的(报文里的 id
--    就是那边的 name/alias), 拿 ds_poll 去解析必然找不到地址 —— 而 ds_poll
--    在拉取档下通常是空的(从没手配过), 于是每条按名字下发的写指令都静默失败,
--    只有一行 write item unresolvable 日志, 平台那头看不出任何异常。
--    alias_map 同理: 上报的 name 字段也要按在用的那份映射, 否则平台上看到的
--    名称和用户配的不是一套
local function active_cfg()
    local f = (poll_slot() == "pull") and cfgstore.load_pull or cfgstore.load_poll
    local ok, c = pcall(f)
    return (ok and c) or nil
end

local M = {}

-- 单元测试用: iot/pullcfg 有没有被拉进来 (12-fix-8)。
-- ⚠️ 2026-12: iot/pullcfg 模块整个退役了(老平台配置拉取), 恒为 false。
--   保留这个接口是因为 tests/lua/test_codesize.lua 还在用它守着
--   "sniff/manual 档不许把平台拉取模块拉进堆"。
function M.pullcfg_loaded()
    return false
end

local S = {}

-- 当前档位: platform 走新协议链路; manual 走用户 broker(老逻辑); 其余不连。
--   lane_hint 只由 set_manual(true) 写(manual 要立刻生效); platform 不设 hint,
--   等 ctrl 把 S.cur 改成 platform 后由 1 秒巡检自然切过去 —— 因为 sniff 也会
--   调 set_manual(false), 不能把 false 直接当 platform。
local function lane()
    if S.lane_hint then return S.lane_hint end
    local m = get_mode()
    if m == "platform" or m == "pollpull" then return "platform" end
    if m == "manual" then
        return mqttcfg.load().manual_on and "manual" or "off"
    end
    return "off"
end

-- 大块分配前按水位回收一次。
-- ⚠️ 完整回收有毫秒级停顿, 所以【只在超水位时做】, 而且放在 iot 的
--   巡检/发布路径上(不在 UART 收帧协程里 —— 那会让环形缓冲溢出丢帧)。
--   现场帧率 52 帧/秒 ≈ 每 19ms 一帧, 几毫秒的停顿是安全的。
--
-- ⚠️ 12-fix-8 (2026-10-28): 现场证明【它救不了大块】。日志:
--     18:27:38.723 reclaim before big alloc: lua=214.4KB -> collected
--     18:27:38.768 topo_sig failed, skip this round: iot.lua:629:
--                  not enough memory for buffer allocation
--   收了垃圾 45ms 后照样切不出 6.4KB 连续块 —— LuatOS 的分配器不合并相邻
--   空闲块, GC 只是把垃圾块还回池子, 拼不出连续大块。
--   所以它现在的定位是"顺带把垃圾清掉, 让中等大小的分配(几百字节到
--   几KB)有货可拿", 不是"腾大块"。真正的解法是少占常驻(12-fix-8 的
--   poll/pullcfg 惰性 require)和把水位判据改对(保险丝 240 → 200)。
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
        -- hold: 分片上传/换配置窗口里【不发起新的 MQTT 连接尝试】。
        --   12-fix 时期的观察: 4G 通但平台连不上时, 每 30~60 秒试一次连接,
        --   一次要占 ~10KB Lua + 30KB sys, 失败后再还回来。11-19 真机实测
        --   空闲水位就在 279K/289K 之间来回跳 —— 上传正好撞进去就少 10KB,
        --   60 点那种"差几 KB"就是被这一下顶死的(见 docs/real-device-e2e.md)
        hold = false, client = nil, dirty = false, backoff = 1,
        published = 0, failed = 0, replied = 0, kick_flag = false,
        -- 12-fix-7: build_fail = 大包拼不出来(U4/拓扑)的次数。
        --   现场那次 U4 停发, 而 pub=60/0 完全看不出来(失败走 pcall 跳过,
        --   不计 failed) —— 这个数进 census, 不为 0 就是"上报已经瘸了"。
        build_fail = 0, reclaim_n = 0,
        recv_pending = nil, pub = nil, sub = nil, subs = nil, device_id = nil,
        last_pub = 0, last_err = nil, client_id = nil, user = nil,
        reject_reason = nil,
        pull = {
            state = "idle", msg = "", result = nil, deadline = 0,
            msg_id = nil, replied = false,
            -- src = "pull"/"push"：这份结果是谁给的。
            -- "push" = 平台主动重新下发，前端没点过拉取。二者走同一套
            -- done+回执链路，只是横幅提示语不同
            src = nil,
            seen = 0,              -- OS time，收到这份配置的时间
        },
        pull_payload = nil,
        -- 平台主动下发、刚落地的配置（push_n/push_err/push_seen）。
        -- 前端靠 R:STAT 5s 轮询发现它（R:PULLCFG 只在用户点拉取时才查），
        -- 所以必须单独挂在 status 段。autosaved 系列告诉前端"这次改动已落盘"
        push_n = 0, push_err = nil,
        autosaved = false, autosave_at = 0, autosave_regs = 0,
        -- U2/U3 的节流状态: meta_sig = 已发出去的网关元数据指纹(不带 nodes 那帧),
        -- topo_sig = 已发出去的拓扑指纹(带 nodes 那帧)。res_at = 上次发 U3
        -- 资源的时间(OS time)。cpu_percent 的两个累加量也在这里, reset 时归零,
        -- 否则重连后会拿上一个生命周期的残留算占比
        meta_sig = nil, topo_sig = nil, res_at = 0,
        -- 12-fix-2: 上次【重建拓扑】的时刻 (os.clock, 秒级单调)。拓扑重建
        --   按 cfg.TOPO_REBUILD_MS 节流, 降 build_nodes 的分配速率。
        --   置 -1e9 = 还没重建过, 第一轮立刻重建(不等闸门)。
        --   ⚠️ 12-fix-4: 这个字段现在只留作观测(真正的闸门在 pubsched),
        --     TOPO_REBUILD_MS 从 5s 改成 30s。
        topo_at = -1e9,
        -- ⚠️ diag-2 fix (2026-10-30): 上次【实际发送】拓扑的时刻。
        --   与 topo_at(重建时刻)分开: census 的 topoago 用这个, 才能看出
        --   "拓扑多久没发出去了"。nil = 从未发送过。
        topo_sent_at = nil,
        -- ⚠️ topo-oom-fix (2026-10-30): send_topo OOM 失败退避状态。
        --   topo_fail_at = 上次失败的 os.clock(), 5 分钟后重置 topo_sig 触发重试
        --   topo_fail_n = 累计失败次数, 进 census 方便观测
        topo_fail_at = nil,
        topo_fail_n = 0,
        -- ⚠️ topo-ack-filter (2026-10-30): 拓扑成功上报的属性 ID 集合。
        --   nil = 还没成功发过拓扑, U4 数据暂不发(平台没有物模型, 发了也白发)。
        --   拓扑成功时由 send_topo 成功路径写入, 用于 build_items 过滤新属性。
        topo_ack_props = nil,
        -- ⚠️ incr-topo (2026-10-30): 增量拓扑状态。
        --   topo_sent_props: 已发送的 property ID 集合 {id=true}, 用于检测新增属性
        --   topo_prop_sig: property 列表指纹(用于检测 prop_ids 是否变化, 避免重建)
        --   topo_sent_sig: 上次成功发送的拓扑签名(用于检测是否需要发送)
        topo_sent_props = nil,
        topo_prop_sig = nil,
        topo_sent_sig = nil,
        -- 12-fix-4: 上次打【结构普查】的时刻 (os.clock, 秒)。每 30 秒一行,
        --   把各常驻结构的条目数 + 堆水位一次列出来 —— 现场一崩, 最后那行
        --   census 就直接指出是哪个数字在涨(不用再猜)。
        census_at = -1e9,
        -- 12-fix-5: 堆水位保险丝的状态。上次强制回收的时刻(os.clock, 秒)
        --   + 累计触发次数(给 census 报)。见 task_main 里的 gc 保险丝。
        gc_at = -1e9, gc_trig = 0,
        -- 上一次普查时的累计计数(帧/点), 用来算帧率 fps / 点率 push
        census_prev = nil,
        busy_s = 0, span_s = 0,
        -- hello_at 是【连接生命周期内最后一次 hello 成功发送】的时间(OS time),
        -- 不是上电时间 —— task_main 靠它算 pollpull 档 30min 重发。置 0 表示
        -- 这个连接还没发过 hello, 重发计时不起跑(否则开机就白发一次)
        hello_at = 0,
        -- LBS 定位结果: {lat, lng} + 取到时间(OS time). 没取到 = nil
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

-- clientId 留空时的默认值: 设备 SN 加一个下划线。
-- 平台签发的凭证就是 "SN_" 这个形状(下划线后面是空的), 不带 ProductId ——
-- 产品不同那段就不同, 写死必然对不上。username 则是裸 SN, 见 try_connect。
-- 填了 client_id 就用手填值, 这里只兜空值。
local function default_client_id(did)
    if not did or did == "" then return did end
    return did .. "_"
end

local function get_topic()
    local did = device_id()
    if not did or did == "" then return nil end
    return string.format(cfg.PLATFORM_GET_TOPIC, did)
end

-- ⚠️ 12-fix-3 (2026-10-28): c 可选 —— 传进来就复用, 不要再 active_cfg()。
--   build_items() 一次调用里原来要 active_cfg() 两次(自己一次 + alias_map()
--   里面一次), 每次都是把整份配置从 fskv 反序列化一遍。现在只取一次。
--
-- ⚠️ 12-fix-9 (2026-10-29): 结果【缓存】, 键 = 配置版本 + 槽位。
--   原来每次都新建这张 name->alias 映射(最多 128 条 ≈ 8KB 垃圾/次),
--   而 attach_names(每次 R:INFER) 和 build_items(每次发布)都要它。
--   配置一天可能只改一次(用户手配 / 平台下发), 写盘时版本号涨 → 缓存失效;
--   槽位(poll/pull)也算进键: 切档读的是另一个配置槽, 别拿串。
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

-- 放掉那张 name->alias 映射。2026-11-13 为 W:CBEGIN(配置上传前排空池子)加的:
--   它是【从配置派生】的, 128 行就是几 KB, 而上传要换掉的正是配置本身。
--   清了不需要任何补偿: 键里带 cfg.version(), 下一次 alias_map() 自然重建。
function M.drop_alias_cache()
    alias_map_cache, alias_map_key = nil, nil
end

-- 推断结果补 name/id: 与上报同一套映射(用户别名表优先, 再 cfg alias_map)
--
-- ⚠️ 12-fix-9 (2026-10-29): 【不再复制行】, 名字表挂到【顶层】。
--   12-fix-6 的做法是"复制一份再挂名字": 每行复制一张 10 字段表(第 9/10 个
--   字段 → Lua 哈希槽 8 涨到 16 → 203 → 363 字节/行)。现场 64 个地址就是:
--     ① 64 张 10 字段表 = 23KB
--     ② 再拼 64 个 id 串 + 64 个 name 串      ≈ 28KB 一次性垃圾
--   加上 alias_map/alias_map 两张映射表(另 ~23KB), 一次 R:INFER 制造
--   ~65KB 短命垃圾。现场(09:14~09:19, 池 294448/307192 = 95.8%)就是这么
--   被打碎的: "alloc 8147 failed" → json encode out of memory →
--   RET:INFER={} → 系统池也见底 → "E/uart system is out of memory!!!" →
--   整机卡死(09:19:03)。
--   现在:
--     · 行【一个字段都不加】(还是 8 字段 8 槽 = 203 字节/行), 常驻不变
--     · 名字表只在【跟默认值不一样】时才有条目(用户改过名的那些, 通常几个):
--         {"regs":[...8 字段的行...], "names":{"reg230":{"id":"x","name":"y"}}}
--     · 零复制, 每行还少两个字段(应答再小 ~30 字节/行)
--   ⚠️ 前端要跟着改: 显示名字时先查 names['reg'+addr], 没有就用 reg<addr>
--      (见 frontend/renderer/app.js 的 renderInfer)。
function M.attach_names(inf)
    if type(inf) ~= "table" or type(inf.regs) ~= "table" then return inf end
    local amap = alias_map()
    local smap = cfgstore.alias_map()   -- sniff 别名表 (用户起的名字)
    local names = {}
    for _, a in ipairs(inf.regs) do
        local k = "reg" .. tostring(a.addr or "")
        local id, name
        -- 2026-11: 优先用推断表行里的 name/id (持久化到 ds_infer 的)
        local rowName = a.name or ""
        local rowId = a.id or ""
        if rowName ~= "" or rowId ~= "" then
            id = (rowId ~= "") and rowId or k
            name = (rowName ~= "") and rowName or id
        else
            -- fallback: 从 ds_alias 读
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
        -- 只有跟默认值不一样才登记 —— 默认值前端自己就能补(reg<addr>)
        if id ~= k or name ~= k then
            names[k] = { id = id, name = name }
        end
    end
    -- 顶层字段(regs/slaves/ignored/stat/total/off/n/pages)原样带过去
    local out = {}
    for k, v in pairs(inf) do out[k] = v end
    out.regs = inf.regs   -- 同一个数组, 不复制
    out.names = names
    return out
end

-- ===== 收拢重复样板的 helper =====
-- 上行帧的 7 个发送点(send_meta/send_topo/send_gw_res/func_reply/reply_config/
-- send_hello/claim_ok 的 did 解析)原来各写一遍"判连接 + pcall + tostring(e)",
-- 抄 7 遍必然改一处漏一处。pub 同时是连接闸门: 未连接就返回 false, "未连接"
local function pub(topic, body, qos)
    if not S.client or not S.connected then return false, "未连接" end
    -- ⚠️ diag-1 (2026-10-30): 捕获 MQTT 原生返回值。
    --   原来 pcall 只判"有没有抛异常", 丢弃了 publish 的返回值 —— 但 MQTT
    --   库完全可能返回 false(broker 拒收/缓冲区满/QoS 降级)而不抛异常,
    --   此时 ok=true, 日志打 "topology posted" 实际是假成功。
    --   改成 pcall(func, ...) 形式同时也省掉每次创建一个闭包(12-fix 系列
    --   一直在压碎片, 闭包也是堆上的短命对象)。
    local ok, result = pcall(S.client.publish, S.client, topic, body, qos or 1)
    if not ok then return false, tostring(result) end
    if result == false then return false, "mqtt publish returned false" end
    return true
end

-- 当前网关 SN, 取不到返回 nil。7 个调用点都要它, 各自判空后报不同的错
local function cur_did()
    local d = S.device_id or device_id()
    return (d and d ~= "") and d or nil
end

-- U3/U7 共用的 [{id,value,ts}] 数组。ts 传 nil 则不带该字段(U7 不要 ts)
-- id 兜底 "unknown": downlink_write 已保证 rid 非空, 但这是平台核销指令的
-- 键, 缺了平台对不上是哪一条, 代价只是一行 or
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

-- csq 为 0 即未注册。全项目只此一处定义 —— send_meta 的 netRegister 字段和
-- net_ready 的建连判据原本是两套同形算法, 口径一旦漂移, 平台看到的注册状态
-- 和设备实际能否建连就对不上, 且两边都不报错
local function net_registered(csq)
    return not (type(csq) == "number" and csq == 0)
end

-- ⚠️ 12-fix-7 (2026-10-28): 把一个从机的点表切成若干块(降级分包用)。
--   切法: 每块 chunk 个点, 块内保持原顺序(平台按 id 覆盖, 顺序不影响)。
--   ⚠️ 只在整包分配失败时用 —— 正常路径一个字节都不变。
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
-- 单测钩子(tests/lua/test_u4_split.lua 用; 设备逻辑不依赖)
M._test_split_points = split_points

-- U4 按子设备逐条上报: /sys/thing/node/property/post/{gwSn}-{n}。
-- n = 子设备序号, 按从机地址升序排(同一份配置只有一个 slave, 所以轮询档
-- 恒为 1; sniff 档才可能有多个从机)。从机地址从 key 里取:
--   sniff 的 key 是 "reg{addr}"(见 bus/mon.lua push_rsp_value, 不带 s<slave>_ 前缀)
--   轮询的 key 是配置里的 name 或 "r{addr}"(见 bus/poll.lua), 不带从机号
--   —— 一份轮询配置只有一个 slave(cfg.normalize_poll), 直接取那份的
-- 少了 -{n} 这个后缀, 平台无法把数据归属到子设备, 上报等于白发
-- ⚠️ 2026-11-03: 预分配共享缓冲区（U4 分包用）
--   表分配可以省 ~2KB/轮（Lua 字符串不可变，字符串那部分省不掉）。
-- ⚠️ 2026-12: 这个块原来放在文件后面（build_items 之后），而 build_items
--   就要用 SHARED_BUF.u4_items —— Lua 的 local 从【声明那行往后】才可见,
--   声明在后面的写法在 build_items 里解析成【全局】SHARED_BUF(nil),
--   一进来就 "attempt to index a nil value (global 'SHARED_BUF')"。
--   publish() 有 pcall 兜着, 现场表现只是"U4 不发了"(日志里 build_items failed),
--   根本看不出是作用域问题 —— 靠 luac -l 看到 GETGLOBAL 才定位到。
--   现在块放在 build_items 之前。
local U4_BUF_SIZE = 64     -- U4 分包上限
local SLAVE_BUF_SIZE = 4   -- 最多 4 个从机

local SHARED_BUF = {
    -- 数据上报用
    u4_items = {},        -- 64 槽（U4 分包）
    u4_by_slave = {},     -- 4 槽（从机分组）
}

-- 初始化预分配槽位
for i = 1, U4_BUF_SIZE do
    SHARED_BUF.u4_items[i] = nil
end
for i = 1, SLAVE_BUF_SIZE do
    SHARED_BUF.u4_by_slave[i] = nil
end

local function build_items()
    -- 2026-11-03: 构建前强制 trim + 双次 GC，确保有足够连续块 (~1KB)
    --   方案 A(阈值 160KB)无效：bfail 仍在 215.6KB 触发，GC 无法整理碎片
    --   改为每次 U4 构建前都清理，虽然增加 CPU 开销但能显著减少 bfail
    pcall(collector.trim_cache)
    local mon = monmod(false)          -- sniff 没跑过就没有"最近请求"要清
    if mon then pcall(mon.trim_reqs) end
    collectgarbage("collect")
    collectgarbage("collect")
    -- ⚠️ 12-fix-3: 先取一次配置, 下面 alias_map(c) 复用它, 别再各自去
    --   active_cfg() —— 那等于把整份配置反序列化两遍。
    local c = active_cfg()
    local amap = alias_map(c)
    local cfg_slave = c and c.slave or nil
    -- 过滤: 只发当前 mode 应该有的 alias, 避免切档残留数据被当成当前数据误发
    -- 例: sniff 累积的 reg<addr> 不该在 pollpull 模式上报
    --
    -- sniff 模式特殊: 旁听推断的 alias 跟 cfg.regs 不对应, 全发 (sniff 自己
    -- 在推断寄存器表, alias 是 reg<addr> 格式, 不在 cfg.regs.name 里)
    --
    -- pollpull/poll/manual 模式: 只发 cfg.regs.name 里的 alias (cfg.regs 是真表)
    -- 平台刚下发时 cfg.regs 是空, build_items 返回空, 不发
    local sniff_mode = get_mode() == "sniff"
    local allowed
    if not sniff_mode and c and c.regs then
        allowed = {}
        for _, r in ipairs(c.regs) do allowed[r.name] = true end
    end
    local by_slave, order = {}, {}
    -- sniff 别名表: 用户在推断表里给 reg<addr> 起的名字, 优先于一切
    local smap = cfgstore.alias_map()
    -- ⚠️ topo-ack-filter (2026-10-30): 拓扑未成功上报前, 不发 U4 数据。
    --   S.topo_ack_props 为 nil 表示还没成功发过拓扑, 平台侧没有物模型,
    --   发数据过去平台也认不出。等拓扑成功上报后, S.topo_ack_props 才会被设置。
    --   2026-11-03: 仅 sniff 模式受此闸门控制。platform 模式从平台拉配置,
    --   平台已知属性, 不需要等拓扑上报。
    local ack = sniff_mode and S.topo_ack_props or nil
    if sniff_mode and not ack then
        -- sniff 模式: 拓扑还没成功上报过, 不发 U4 (返回空 items)
        return {}
    end
    for k, d in pairs(collector.get_all_latest()) do
        local vs = MqttUtil.jnum(d.value)
        if vs then
            -- V1-4 合宙: sniff 用 mon.infer 的 slave, 其他用 cfg_slave
            -- 原代码 reg<addr> 格式硬编码 slave=1, 多从机场景会错位
            local slave
            if sniff_mode then
                local infer_data = mon and mon.infer and mon.infer()
                slave = (infer_data and infer_data.slave) or 1
            else
                slave = cfg_slave
            end
            if slave and (sniff_mode or allowed == nil or allowed[k]) then
                -- id: 别名表配了用别名, 否则用键本身; name: 名字 > 别名 id > cfg alias > 键
                local sa = smap[k]
                local pid = (sa and sa.id ~= "" and sa.id) or k
                -- ⚠️ topo-ack-filter: 只发拓扑里已成功上报的属性。
                --   新发现的属性(不在 ack 里)暂时不发, 等拓扑更新后再发。
                --   避免平台收到物模型里没有的属性数据, 导致数据被丢弃或报错。
                --   2026-11-03: 仅 sniff 模式受此过滤, platform/manual 的 ack=nil 直接放行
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
    -- ⚠️ 2026-11-03: 使用预分配缓冲区，避免每次创建新表
    local items = SHARED_BUF.u4_items
    for i = 1, #items do items[i] = nil end
    for n, slave in ipairs(order) do
        local pts = by_slave[slave]
        -- 2026-11-03: 超过 64 个点直接拆分(不试整包), 避免大包分配失败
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
            -- ⚠️ 12-fix-7 (2026-10-28): 整包拼不出来时【降级分包】。
            --   现场(41 分钟): lua=222KB/300KB, table.concat 一次要 ~6KB 连续块
            --   -> "not enough memory for buffer allocation" -> U4 停发;
            --   同期拓扑那条只要 1.2KB 也失败 —— 说明不是"包太大", 是池子碎了。
            --   先试整包(正常路径一个字节不变, 平台行为不变), 失败才按块拆,
            --   同一个 topic 分几条发。总发不出去和只发一半, 当然是后者好。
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

-- ===== 新平台协议($vkbox/v1)上行 =====
-- 只发 collector 里已采到的点; id 直接用配置里的 name(平台属性 id 就是它)。
-- 60 点 payload ≈ 3KB, 一次拼成; 失败由下一轮调度重试。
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

-- 平台下发 config.apply 的落盘回调(由 vkboxlite_link 调用)。
-- 链路层已经先销毁 MQTT client 并 GC, 这里再停轮询、收两轮垃圾,
-- 把连续块让给 normalize/save —— 60 点落盘 ~28KB, 不腾就是 OOM。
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
    -- 平台对账用的版本号: 用下发包里的 baseRevision(与探针实测一致),
    -- 不是内容哈希 —— 平台 publish-status 认的是这个数字。
    local rev = tonumber(parsed.baseRevision) or 0
    return true, nil, rev
end

-- platform 档 1 秒巡检: 连上后先补一发, 之后按 interval_s 节奏发 telemetry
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

-- 单协程管两条腿: platform 走新链路, manual 走老 task_main。
-- 切档时 ctrl 会改 S.cur, 这里 1 秒内自然发现并换腿。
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

-- 识别闸门 (2026-10): sniff 档识别未成功(识别中/无结果/兜底失败)时不上报。
-- 详见 lua/README.md「识别未成功前不上报」
local function pub_blocked()
    if get_mode() ~= "sniff" then return false end
    local st = mon_status()
    if st.detecting then return true end
    local d = st.detected
    if not d or d.baud == nil then return true end
    if d.fallback then return true end
    return false
end

-- U4 子设备数据上报。topic = profile 出的 base, 是否加 -{n} 后缀看档位:
--   自动档 = PLATFORM_PUB_TOPIC 固定常量, 按 V3 契约拼 -{n}
--   手动档 = 用户填的 pub_topic, 原样用不加后缀
-- -{n} 是平台认子设备用的: 少了平台认不出数据归属哪个子设备, 上报等于白发。
-- 但手动档连的是用户自己的 broker、用用户自己的命名, 用户也按原样订阅 ——
-- 加个 -1 之后平台那头什么都收不到(实测踩过), 所以手动档不加
local function publish()
    if not S.client or not S.connected then return false end
    -- 识别未成功前不上报 (见 pub_blocked)
    if pub_blocked() then return false end
    -- idle 模式短路: collector.dataCache 可能残留之前切档前的数据, idle 不该发
    -- (跟 should_pub_platform 一样, idle 不上送任何平台数据, 包括 U4)
    if get_mode() == "idle" then return false end
    -- pcall: build_items 里拼上报 body 也是大字符串, 一次分配失败不该掀掉
    -- 整个 task (2026-10, 与 topo_sig 同一个道理)
    -- ⚠️ 12-fix-7: 拼之前先按水位回收一次 —— 现场 41 分钟时 77 个点的
    --   ~6KB 整包申请不到, U4 直接停发(日志里 pub=60/0 看不出来)。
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
    -- ⚠️ 12-fix-4: mqttcfg.load() 原来在下面那个循环里(每从机一次),
    --   而它每次都要 fskv.get + json.decode 整份 MQTT 配置。提到循环外。
    local mc = mqttcfg.load()
    local manual = mc.manual_on
    local qos = mc.qos
    local any = false
    for _, it in ipairs(items) do
        local topic = manual and base or (base .. "-" .. it.idx)
        -- ⚠️ diag-1 (2026-10-30): 同 pub() —— 捕获 MQTT 原生返回值, 不再丢弃。
        --   result==false 说明 MQTT 库内部拒绝了这个包(缓冲区满/broker 限流),
        --   跟 pcall 失败(抛异常)一样计入 failed, 日志里写清原因。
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
        -- 2026-11-03: 每发完一包主动 GC，回收临时 JSON 字符串 (~1KB)
        --   单从机分包后 3-6 个包连续发送，每包 ~1KB 临时字符串，
        --   不立即回收会累积到下次 GC 周期 (15 秒)，加剧碎片化
        collectgarbage("collect")
    end
    if any then
        -- 12-fix-4: 脏标记交给 pubsched 统一管(这里只留个镜像给 R:STAT 看)
        pubsched.sent("prop")
        S.dirty = false
        S.last_pub = os.time()
    end
    return any
end

-- ===== 结构普查 (12-fix-4, 2026-10-28) =====
--
-- 为什么要有: 2026-10-28 现场崩了两次, 光看 mem 水位看不出"是哪个结构在涨"
-- (used 一直在 260~277KB 之间晃, 活对象和垃圾混在一起分不清)。
-- 这一行把关键结构的条目数 + 堆水位一次列出来, 现场一崩, 最后那行
-- census 就直接指出是谁在长。
--
-- 成本: 一次 string.format + 一次 collectgarbage("count"), 30 秒一次。
--   ⚠️ 绝不能用 collectgarbage("collect") —— 那是完整回收, 有毫秒级暂停,
--      放热路径上有让 UART 环形缓冲溢出的风险。这里只【读】count。
--
-- ⚠️ 12-fix-5 (2026-10-28): 单位写错了, 这一行一直是瞎的!
--   原来打的是 collectgarbage("count") / 1024, 可 LuatOS 这个接口【返回的
--   就是 KB】(不是标准 Lua 的字节) —— 于是每一行都打成 "lua=0.2KB",
--   现场看着像"堆才用了 0.2KB", 白白误导了两轮排查。设备上
--   R:STAT 的 lua_kb 字段(直接取 count)显示的是 190~231, 才是真水位。
--   现在 census 和 R:STAT 用同一个口径, 两边数字能对得上。
--
-- 追加的两个字段(fps / push)是为了直接看出【垃圾产生速率】:
--   现场 48 帧/秒 × 每帧 ~1.2KB 垃圾 ≈ 58KB/秒, 300KB 的堆几分钟就碎。
--   fps/push 一升高, 就说明分配量又上去了。
local function census()
    local cs = collector.stats()
    local ms = mon_status()
    local ps = pubsched.status()
    -- 帧率/点率: 跟上一次普查比(上次的时间戳存在 census_prev.clock 里)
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
    -- ⚠️ diag-2 (2026-10-30): 加 toposig / topoago 两个字段。
    --   S.topo_sig 和 S.topo_sent_at 分别记录【上次发送】的指纹和时间。
    --   崩溃前最后一行 census 能直接看出: 拓扑指纹有没有变(推断表在动)、
    --   拓扑多久没发出去了(>60s 就是拓扑这条已经瘸了)。不用翻几百行日志
    --   找 "topology posted"。
    --   topoago = os.clock() - S.topo_sent_at(os.clock 单调秒);
    --   初始值 nil → 判"从未发送"显示 -1。
    --   ⚠️ 注意: 原来用的 S.topo_at 是【重建】时间(每 30 秒刷新), 不是发送
    --      时间, 会导致 topoago 永远 0~30s, 没有诊断价值。已改为 S.topo_sent_at
    --      (在 send_topo 成功时设置, 见 ~2207 行)。
    local topoago = -1
    if S.topo_sent_at and S.topo_sent_at > 0 then
        topoago = math.floor(os.clock() - S.topo_sent_at)
    end
    -- topo-ack-filter: 统计已确认属性数(拓扑成功上报的属性)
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
        -- 12-fix-7: 大包拼不出来(U4/拓扑)的次数。现场 41 分钟那次 U4
        --   整整停发, 而 pub=60/0 看不出来(失败走 pcall 跳过, 不计 failed)
        --   —— 这个数不为 0 就是"上报已经瘸了"。
        S.build_fail or 0,
        -- rc = 大包分配前主动回收的次数(水位 >200KB 才回收)
        S.reclaim_n or 0,
        -- 12-fix-8: err = 旁听解析出错次数(含丢帧), aerr = 其中"堆分配失败"
        --   导致的丢帧(新加的 pcall 兜底记的)。aerr 不为 0 = 堆又在吃紧,
        --   设备没崩但已经开始丢帧了 —— 这是崩溃前的先行指标。
        ms.errs or 0, ms.alloc_err or 0,
        tostring(S.topo_sig or "nil"), topoago,
        -- topo-oom-fix: send_topo OOM 累计失败次数。>0 = 拓扑发不出去,
        --   平台侧物模型可能缺属性。5 分钟退避重试。
        S.topo_fail_n or 0,
        -- topo-ack-filter: 拓扑已成功上报的属性数。U4 只发这些属性的数据。
        --   tack=0 表示拓扑还没成功上报过, U4 暂不发(平台没有物模型)。
        --   tack < rows 表示有新属性还没被拓扑覆盖, U4 暂不发新属性数据。
        tack))
end

-- ===== U2 拓扑上报 / U3 网关资源 / U7 指令回执 =====
-- 三条都是"发布", 与订阅清单无关(broker 负责路由, 见 build_subs 上头那段)。
-- body 字段名/结构照平台文档 V3 的示例, 一个不多一个不少 —— 少字段平台解析
-- 不出, 多字段平台可能按未知字段整包拒收

-- Lua 堆/系统内存信息: 返回 total, used; 取不到返回 nil, nil
-- Air780EP 堆约 300KB, mqtt.create 需要连续块, 建连前打印便于定位 OOM。
-- 只依赖 rtos(第 8 行就 require 了), 所以放这么前: U3 要用它算 ram_percent
local function heap_info()
    if not rtos or type(rtos.meminfo) ~= "function" then return nil, nil end
    local ok, a, b = pcall(rtos.meminfo, "sys")
    if not ok or type(a) ~= "number" then return nil, nil end
    return a, b
end

-- Lua 堆真实用量 (KB)。rtos.meminfo("sys") 读的是【系统内存】不是 Lua 堆,
-- 拿它判断"还剩多少空间"是不准的 —— LuatOS 的 Lua 堆是固定内存池 + 独立
-- big block, 大字符串要的是【连续大块】, 总量够也未必拿得到(碎片化)。
-- collectgarbage("count") 只读不触发回收, 放在上报路径上不影响实时性。
--
-- ⚠️ 绝对不要在这里用 collectgarbage("collect"): 那是真回收, 有毫秒级暂停,
--   放在热路径上有让 UART 环形缓冲溢出的风险。本文件里 collect("collect")
--   只出现在 destroy_client() 和 OOM 兜底两处, 都不在 UART 路径上。
--
-- ⚠️ 内存水位插桩已摘除 (12-fix-2, 2026-10-27)。
--   原来 build_nodes() 里每轮打两行 "mem bn infer/nodes" (collectgarbage
--   ("count") 读真 Lua 堆用量)。摘掉的理由:
--     1) 它自己就是热路径上的分配(两次 string.format + 两次 collectgarbage
--        调用), 每秒 2 行;
--     2) 常态下它被门槛(MEM_LOG_KB=210)挡住时, 三处 lua_kb() 调用仍然是
--        实打实跑着的, 白花;
--     3) 真正的水位现在从 R:STAT 的 lua_kb 字段看(零常态开销, 前端想看就看),
--        真要报警再单独加阈值检查。
--   ⚠️ 千万别改回 collectgarbage("collect") —— 那是真回收, 有毫秒级暂停,
--      放热路径上有让 UART 环形缓冲溢出的风险。
--
-- 只给 status() 用: R:STAT 是 5s/次的人工查看路径, 在这里读一次堆水位
-- 零常态开销 (原来挂在 build_nodes 的每秒热路径上才是浪费)。
-- ⚠️ 读的是【真 Lua 堆用量】。别用 rtos.meminfo("sys") —— 那是系统内存,
--    实测和 Lua 堆差 3 倍 (同刻 sys 报 67KB/198KB, 这里报 ~200KB)。
local function lua_kb()
    return collectgarbage("count")
end

-- ⚠️ 2026-12: 老平台的拓扑拼串(serial_json)删了 —— 只被 build_topo 用,
--   那段整个退役。新协议的 node.register 里串口参数由
--   vkboxlite.payload_node_register 自己带。

local function fw_num()
    local v = _G.VERSION or ""
    local a, b, c = v:match("^(%d+)%.(%d+)%.(%d+)")
    if not a then return 0 end
    return tonumber(a) * 10000 + tonumber(b) * 100 + tonumber(c)
end

-- 不带 nodes 的那帧: 网关元数据。字段名/类型照平台 V3 文档示例, 一个不多一个
-- 不少 —— 少字段平台解析不出, 多字段可能按未知字段整包拒收。
-- 无源的字段(imei/iccid/longitude/latitude)按注释留空或整项不发, 不编假值
-- 19-fix: deviceName 字段按 mode 分流:
--   manual/platform 模式: 留空字符串 (用户决策 2026-10-16)
--   sniff 模式: 不动, 仍用 "VKBOXLite-" .. did
local function send_meta()
    local did = cur_did()
    if not did then return false, "无 SN" end
    -- 识别未成功前不上报 (见 pub_blocked)
    if pub_blocked() then return false, "识别未完成" end
    local csq = MqttUtil.mcall(mobile, "csq")
    if type(csq) ~= "number" then csq = nil end
    local p = {}
    -- V3 平台要求顶层 vendor/model/fwVersion (元数据帧和拓扑帧都要带)
    -- 记录 1: send_meta 删 vendor/model/fwVersion (用户决策, send_topo 跟 send_hello 保留)
    p[#p + 1] = string.format('"sn":%s', MqttUtil.jstr(did))
    p[#p + 1] = string.format('"deviceSn":%s', MqttUtil.jstr(did))
    p[#p + 1] = string.format('"imei":%s', MqttUtil.jstr(MqttUtil.imei(mobile)))
    p[#p + 1] = string.format('"iccid":%s', MqttUtil.jstr(tostring(MqttUtil.mcall(mobile, "iccid") or "")))
    p[#p + 1] = string.format('"fw":%s', MqttUtil.jstr("v" .. (_G.VERSION or "0.0.0")))
    p[#p + 1] = string.format('"firmwareVersion":%d', fw_num())
    p[#p + 1] = string.format('"hw":%s', MqttUtil.jstr(cfg.PLATFORM_MODEL))
    p[#p + 1] = string.format('"capabilities":[%s]', '"modbus","mqtt"')
    -- 19-fix: deviceName 按 mode 分流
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
    -- deviceType 固定 3 (产品定义: 网关). locationWay 0=未定位/2=LBS 成功
    p[#p + 1] = '"deviceType":3'
    p[#p + 1] = '"locationWay":' .. (S.lbs and "2" or "0")
    -- LBS 取到时加经纬度 (成功改 2 + 加两字段); 取不到按 send_meta 上方
    -- "无源不发"规矩整项不写, 不编 0/0 假装定位
    if S.lbs then
        p[#p + 1] = string.format('"latitude":%.6f', S.lbs.lat)
        p[#p + 1] = string.format('"longitude":%.6f', S.lbs.lng)
    end
    -- V3 平台 ts 毫秒 (13 位)
    -- ⚠️ 12-fix-11 (2026-10-29): ts 改用 MqttUtil.ms_of(os.time())。
    --   原来写的是 os.time()*1000 —— 32 位固件上这是【整数回绕】:
    --   实测 os.time()*1000 = -2036609728(负数!), 因为 1.75e9 × 1000
    --   早就超出了 32 位整数的范围, Lua 5.3 的整数乘法直接绕回去。
    --   ms_of() 是框架里早就有的正确写法(秒 → 13 位毫秒串, 绕开 int32)。
    --   ⚠️ ts 的 JSON 类型从"数字"变成"字符串" —— U4 的 ts 本来就是字符串
    --   (平台在收 ✓), 这里跟 U4 保持一致。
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

-- LBS 单基站免费定位 (合宙 lbsLoc2 默认扩展库).
-- 失败返回 nil, 成功返回 {lat, lng}. lbsLoc2.request 返回 lat/lng 是 string
-- (整数 3 位 + 小数 7 位, 例 "031.1346219"), 这里 tonumber 转 number 便于
-- fingerprint 算等值比较
local function lbs_request()
    if not lbsLoc2 or not mobile then return nil end
    -- 必须先扫基站, 不扫 lbsLoc2 内部 getCellInfo 取不到就直接 return nil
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

-- U3: 网关自身资源。口径要说清, 否则平台拿阈值做告警会定错:
--   ram_percent  = rtos.meminfo("sys") 已用/总量, 真实系统内存(比 Lua 堆全)
--   uptime_sec   = os.clock() 秒级单调计数, 开机起算, 不受 NTP 跳变影响
--   cpu_percent  = 本框架主循环的忙碌占比(真实测量, 不是 MCU 的 CPU 占用率)。
--                 LuatOS 没有 OS 级 CPU 接口(README 记过 fsinfo/fs 都不存在),
--                 与其编一个 0 骗平台, 不如报一个能测的量。平台若按 90% 做
--                 CPU 告警, 得知道这个口径 —— U5 告警本次不做(已确认)
-- U5 资源告警阈值表 (百分比)
local EVENT_THRESHOLD = { ram = 85, cpu = 90, disk = 90 }

-- LuatOS 平台文件系统用量。rtos.fsinfo(path) 返回 total,used。内核没
-- 暴露就返回 nil — 该资源不参与告警, 不影响其他两个。
local function disk_used_pct()
    if not rtos or type(rtos.fsinfo) ~= "function" then return nil end
    local ok, total, used = pcall(rtos.fsinfo, "/")
    if not ok or type(total) ~= "number" or total <= 0 then return nil end
    return math.floor(used * 1000 / total) / 10
end

-- U5: 资源告警。payload 严格按 V3 文档 (sn/type/subtype/level/value/threshold/ts)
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

-- 上升沿触发: value>=threshold 时只在状态从 false→true 的瞬间上报,
-- 状态保持不刷; 回到 threshold 以下把状态清掉, 下次越界再上报。
-- 节流 30s 防止阈值附近抖动连续上报。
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
    -- 识别未成功前不上报 (见 pub_blocked)。U5 资源告警的判定在函数末尾
    -- (check_event_threshold), 这里一并挡掉 —— 识别扫描吃 CPU, 忙碌占比
    -- 虚高容易撞 cpu>=90 阈值, 误发一条资源告警给平台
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
    -- V1-5 合宙: 无论成功失败都推进 res_at, 避免失败后死循环重试
    S.res_at = os.time()
    if not ok then return false end
    -- 占用比是"上一个区间"的值, 发完就归零重新攒。不清的话 busy 一直涨而
    -- span 涨得更快, 占比会越算越小, 平台看到的是个单调下降的假曲线
    S.busy_s, S.span_s = 0, 0
    -- U5 阈值检测: 上升沿触发, 防刷屏
    check_event_threshold(ram, cpu)
    return true
end

-- ⚠️ 2026-12: U7 指令回执(func_reply)删了 —— 它的唯一调用点是老平台的
--   handle_downlink(property/set 的回执), 那条路整个退役。新协议的指令回执
--   走 $vkbox/v1 的 .../result, 由 vkboxlite_link 发。
--
-- 订阅清单。
--
-- ⚠️ 2026-12: 老平台那 5 条 (/sys/thing/gw/config/get、gw/service/invoke、
--   node/service/invoke、gw/property/set、gw/property/get) 整块删掉了。
--   理由有两个:
--     ① 新协议只订 $vkbox/v1/b/{bindingId}/c/{ver}/command 一个 topic,
--        订阅由 iot/vkboxlite_link.lua 负责, 不走这里;
--     ② 新凭证的 ACL 只放行 $vkbox/v1/... —— 订老 topic 会被 broker 直接
--        断连(1005), 表现为"刚连上就掉线", 极难查。
--   手动档的唯一入口是用户自己填的 sub_topic, 这条一直都在。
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

-- 销毁 client。on_mqtt 的 error 分支也要调, 所以必须定义在它之前
-- (local function 是词法作用域, 写在后面会让 on_mqtt 里那个名字解析到全局 nil)
local function destroy_client()
    if S.client then
        -- 先关自动重连再断开, 否则断开后库仍会自行重连, 留下僵尸 client 占十几 KB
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
        -- 12-fix-4: 新连接要重新报到 —— pubsched 的闸门状态也得重置,
        --   否则重连后第一次上报还要再等 30 秒(闸门是按上次发送时间算的)。
        pubsched.reset()
        -- 每个新连接都要重新报到。reset_state 只在 start() 时跑, 不断线重连
        -- 不会清 hello_at —— 不清的话重连后 task_main 的"连接后补发"分支
        -- (判 hello_at == 0)永远不成立, 平台那头看到的是设备中途消失再回来,
        -- 而没有任何 hello
        S.hello_at = 0
        -- meta_sig 同理: 重连后 task_main 的"指纹变了就发 send_meta"分支
        -- 不会重置 meta_sig, 指纹不变就不发, 平台 / 用户 broker 拿不到最新
        -- 元数据。清掉后下一轮 loop 必发第一帧 (跟 hello_at 同套路)
        S.meta_sig = nil
        local subs = build_subs()
        S.subs = subs
        S.subscribed = false
        -- qos 只取一次: mqttcfg.load 要读 fskv 解 JSON, 挂在循环里等于每个 topic 解一遍
        local qos = mqttcfg.load().qos
        for _, t in ipairs(subs) do
            local sok, serr = pcall(function() cli:subscribe(t, qos) end)
            -- 订阅成功才算已订阅, 否则 status 失真
            if not sok then log.warn("iot", "subscribe fail:", t, tostring(serr)) end
            S.subscribed = S.subscribed or sok
        end
        log.info("iot", string.format("conack ok, subscribed=%s, topics=[%s]",
            tostring(S.subscribed), table.concat(subs, " ")))
    elseif event == "recv" then
        -- ⚠️ 2026-12: 老平台的下行分发(handle_downlink)删了 —— 平台档走
        --   $vkbox/v1 的 vkboxlite_link 自己收自己分发; 手动档收的是用户自己
        --   broker 上的东西, 老协议那套(property/set 写寄存器等)不再需要。
        --   这里【不丢弃】: 记一笔, 便于现场看"到底有没有人在发"。
        S.rx_frames = (S.rx_frames or 0) + 1
        S.rx_last_topic = tostring(data)
    elseif event == "disconnect" or event == "error" then
        S.connected = false
        S.subscribed = false
        -- CONACK 0x05 = 平台拒绝(未授权)。LuatOS C 库只打日志, 码值到不了
        -- Lua 层, 这里单独记一个 reject_reason。
        -- 不能塞进 last_err: try_connect 等满 15s 后会把它覆盖成
        -- "conack timeout", 拒绝原因就丢了(线上正是如此)。
        --
        -- 凡是 error 事件都记一条, 不能只认 conack: 域名解析失败 / TCP
        -- 建连失败同样只给事件不给码值(实测 data = "connect")。
        -- 两者混成一句 "conack timeout" 的后果是现场把"域名写错"当成
        -- "平台拒了", 照着 README 去补账号密码, 排查方向整个反了。
        --
        -- conack 来了就不再被别的 error 覆盖: 一次被拒会连收两条
        -- (先 error conack, 再 error other —— 线上实测如此), 后者是
        -- 库在拆 socket 时补发的, 语义上更弱。若让它覆盖, 页面上
        -- "平台拒绝"就变成了"连不上", 排查方向又反了。
        -- conack 成功和 reset_state 都会清掉 reject_reason, 不留残影。
        if event == "error" then
            local d = tostring(data)
            if d == "conack" or not S.reject_reason then
                if d == "conack" then
                    S.reject_reason = "平台拒绝连接(CONACK 0x05 未授权), 检查地址/端口或补用户密码/凭证密码"
                else
                    S.reject_reason = "连不上服务器(" .. d .. "): 域名解析不到或端口不通, 核对 host 拼写"
                end
            end
            -- 立刻销毁 client, 不要再等 try_connect 满 15s:
            -- broker 拒绝是毫秒级就给出结论的(实测 293ms 回 CONACK 0x05),
            -- 而 autoreconn(false) 已设、库不会重连, 留着它纯占十几 KB 堆,
            -- 还让"被拒"看起来像"没响应" —— 现场改完配置要多等一轮 15s 才生效。
            -- S.client 置 nil 同时是 try_connect 等待循环的失败判据
            destroy_client()
        end
        log.warn("iot", event, tostring(data))
    end
end

-- 能否建连: 只有"明确知道没注册"才算不能。mobile 库缺失时返回 true ——
-- 没有依据就不能拦着连接, 那是把"测不出"当成"连不上"
local function net_ready()
    -- 11-25: CSQ=99 是 3GPP 的"未知/检测不到", 和 0(未注册) 一样【连不上】。
    --   原来只挡 0, 无卡/无信号的设备可能被当成"已注册"→ 反复建客户端去撞
    --   conack timeout; 真机实测稳态被试连占到只剩 ~9KB(60 点连 uart.setup
    --   的 1KB 都拿不到)。这里只影响"要不要发起连接", 上报给平台的
    --   netRegister 字段仍走 net_registered 原算法。csq 变回真实值后
    --   下面的 wait_kickable(10000) 会自然接上, 不是一次性判定。
    --
    -- 11-26 真机补刀: 【拿不到 csq】也必须算"不能连"。
    --   无卡时 mobile 库在, 但 csq 回 nil(模组没注册/没卡), 而 mcall 的 nil
    --   和"库不存在"是同一个 nil → net_registered(nil) = true → 放行去
    --   mqtt.create。实测代价: idle 264952 → 285448(+20.5KB, 一次性且不归还),
    --   60 点分片上传当场挂在第 4/5 片(93% 水位, max 6144)。
    --   有 mobile 却量不到 csq, 就是没有"能连"的依据 —— 拦下来, 每 10s 再看。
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
    -- 18-fix: 必须有 SN 才能建连, 不再有 allow_no_sn 旁路
    if not did or did == "" then return false, "no sn" end
    S.device_id = did
    -- 凭证和 topic 都按 manual_on 取: 手动档用前端填的 user/pass/pub_topic/
    -- sub_topic, 自动档用户名留空(iot 兜底填 SN) + 首页那份 MQTT凭证密码,
    -- topic 用 PLATFORM_* 固定常量(见 mqttcfg.profile)
    local prof, terr = mqttcfg.profile(did)
    if not prof then return false, terr end
    S.pub, S.sub = prof.pub, prof.sub
    -- B 模型: clientId = "SN_"(见 default_client_id), username = 裸 SN,
    -- 密码是平台签发的凭证密码。
    -- 填了 client_id/user 才用手填值, 否则一律按平台格式兜底
    local cid = c.client_id ~= "" and c.client_id or default_client_id(did)
    S.client_id = cid
    local user = prof.user ~= "" and prof.user or did
    S.user = user
    -- Air780EP Lua 堆约 300KB, mqtt.create 需要连续块; 建连前先 GC + 记录堆
    collectgarbage("collect")
    local h1, h2 = heap_info()
    log.info("iot", "create mqtt", c.host, c.port, "heap total=" .. tostring(h1) .. " used=" .. tostring(h2))
    -- 连之前把 CONNECT 关键参数打全。平台回 CONACK 0x05(未授权)时,
    -- 现场直接对照这行看 clientId/用户名发了什么, 不用猜
    log.info("iot", string.format("connect: host=%s port=%d ssl=%s clientId=%s user=%s clean=%s",
        c.host, c.port, tostring(c.ssl), cid, user, tostring(not c.keep_session)))
    local okc, cli = pcall(mqtt.create, nil, c.host, c.port, c.ssl)
    if not okc or not cli then return false, "mqtt.create 失败: " .. tostring(cli) end
    S.client = cli
    -- 空串要传 nil: auth() 只判指针非空就认为"有用户名", 会把零长
    -- 用户名字段塞进 CONNECT 包, 部分平台(EMQX/NanoMQ)据此判未授权,
    -- 回 CONACK 0x05。绝大多数平台只认地址+端口, 不能白送一个空用户名。
    -- 但本平台(B 模型)必须带 username = {sn}, 所以 user 在上面已经兜底成 SN,
    -- 到这里必然非空, 不会触发上面那个坑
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
    -- 等 CONNACK。client 被销毁即已失败(on_mqtt 的 error 分支会立刻销毁),
    -- 这时要立即返回真实原因: 拒绝是毫秒级结论, 等满 15s 只会让 backoff
    -- 叠加上去, 现场改完配置慢一轮才生效, last_err 还会被假写成超时
    local waited = 0
    while waited < 15000 do
        if S.connected then return true end
        if not S.client then break end
        if sys then sys.wait(100) end
        waited = waited + 100
    end
    if not S.connected then
        destroy_client()
        -- 有 reject_reason 就用它, 它比这句兜底准确得多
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
    -- 新协议: 落盘后只需发一句 config.report(链路层会带最新 revision);
    -- 配置回执(result)由 vkboxlite_link 在 apply 后自己发。
    if lane() == "platform" then
        local lk = get_link()
        if lk then lk.request_report() end
        return true
    end
    -- ⚠️ 2026-12: 老平台的 U6 回执(/sys/thing/gw/config/reply)删了 ——
    --   它核销的是平台 config/get 快照的 msgId, 那条链路整个退役。
    --   manual 档没有"平台配置"可回执, 返回 true 让调用方(W:CFG 落盘后)
    --   别把它当失败。
    return true
end
M.reply_config = reply_config

-- ⚠️ 2026-12: 老平台的拉取状态机(connecting/helloing/waiting)整段退役,
--   所以【任何档都没有"正在拉取"这回事】了 —— platform 档靠 config.report
--   + config.apply, 不等快照; manual/sniff 不连平台。
--   保留这个接口是因为 cmd.lua 的 W:PULLCFG 用它判忙。
function M.pulling()
    return false
end

-- 不要求 MQTT 已连上: 只要配好服务器地址/端口, 设备自己去连, 连上再握手。
-- 这是新设备首次使用的正常顺序(先配 MQTT, 再拉配置)。
-- 切换 MQTT 手动/自动档。由 ctrl.switch_mode 在切 485 模式时调用:
--   poll(手动配置)    -> true   只订用户自己填的 topic
--   poll(拉取配置)    -> false  订平台 4 条, 否则 hello 发出去没人应答
-- 手动/自动没有混搭场景(要么全手配, 要么全平台拉), 所以档位直接跟模式走。
--
-- 为什么要 destroy+kick: 订阅清单 build_subs() 挂在 conack 上, 已连接的
-- client 不会自己重读一遍。不断开重连的话, 从拉取档切回手动档后设备还订着平台
-- topic, 看起来像"手动配置没生效"。断开重连只是丢一次心跳周期, collector 的
-- 数据和寄存器表不动
-- mode 是【档位意图】(ctrl.switch_mode 传): manual / platform / sniff / idle。
--   必传: sniff 档也调 set_manual(false), 只看 bool 分不清"要去平台"还是
--   "只是把手动订阅清掉" —— 早先版本就是在这里把 sniff 误切成了平台链路。
function M.set_manual(on, mode)
    on = on and true or false
    if type(mode) ~= "string" then
        mode = on and "manual" or "platform"
    end
    mode = mode:lower()
    -- ⚠️ 不再改 mqttcfg: platform 的凭证在 fskv 的 vb_bind, manual 的凭证在
    --   mqttcfg。老实现切 platform 时把 host/port 重置成平台默认值、normalize
    --   又清掉手动档的 user/pass —— 切回 manual 用户的 broker 就没了。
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
        -- 进 platform: 先把旧 client 收掉(省 ~20KB), 链路由 lane_loop 起来
        collectgarbage("collect")
    else
        -- 回 manual/sniff: 停掉新链路, 让老 task_main 接管(manual)或不连(sniff)
        local lk = get_link()
        if lk then lk.stop() end
    end
    log.info("iot", "lane -> " .. mode)
    return true
end

function M.pull_start()
    -- platform 档: 新协议不需要 hello/等待 configSnapshot。
    --   链路连上就会自动发 config.report, 平台按需下发 config.apply。
    -- ⚠️ 判据用 plat_pending(ctrl 明确说了"要去 platform"), 不用 get_mode():
    --   ctrl 调 pull_start 时 S.cur 还没改, get_mode() 还是旧档位。
    if S.plat_pending or lane() == "platform" then
        local lk = get_link()
        if not lk then return false, "vkboxlite_link 不可用" end
        -- 落盘回调先装上再开链路: 开机这条路 pull_start 比 iot.start 早,
        --   平台要是这会儿就下发 config.apply, 没回调会回 failed
        if not lk.S.on_apply then lk.S.on_apply = platform_on_apply end
        lk.start()
        lk.request_report()
        S.pull.state = "done"
        S.pull.msg = "platform 档: 等待平台下发"
        S.pull.result = nil
        return true
    end
    -- sniff/idle/manual 档: 老平台的拉取协议已退役, 这里不连任何 broker。
    --   (sniff 以前会向平台报拓扑, 现在没有等价协议 —— 保持"不连"最省事)
    -- ⚠️ manual 也走这条: 手动档连的是用户自己的 broker, 平台那套
    --   config/get 已经没了。返回 false 而不是 true, 让 W:PULLCFG 如实
    --   回失败(前端在 platform 档才用这个按钮, 手动档点不到)。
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
    -- 非 platform 档: 没有拉取这回事了(老平台协议退役)。
    --   仍回一个结构完整的表, 前端 R:PULLCFG 的解析路径不用改。
    return {
        state = "idle",
        msg = "该档不连平台",
        src = "none",
        replied = 0,
        push_n = 0,
    }
end

-- U1 hello。payload 的 6 个字段照文档 V3 契约，另带两个自述字段。
-- ⚠️ 2026-12: 老平台协议退役后, 现在只剩【手动档】还会发这一帧 ——
--   进 manual 档时 ctrl 调 iot.hello() 发一次, 让用户自己的 broker 知道
--   设备上线(老行为原样保留)。platform 档的"上线"是 node.register +
--   config.report(vkboxlite_link), 不走这里。
-- 返回 true, onboardingMode / false, err
local function send_hello()
    if not S.client or not S.connected then return false, "未连接" end
    local did = device_id()
    if not did or did == "" then return false, "无 SN" end
    -- hello topic 走固定平台常量(不再可配)。上面已经判过无 SN, 这里
    -- did 一定是非空串, format 拼出来就是带 SN 的完整 topic
    local topic = string.format(cfg.PLATFORM_HELLO_TOPIC, did)
    -- topicFormat 固定 v3：自述 topic 形状，消除"平台硬编码旧版 / 固件烧新版"
    -- 漂移导致下行 topic 错位（指令全丢且无报错）。
    --
    -- onboardingMode 按当前 485 档位如实报(文档: sniff/platform/manual):
    --   sniff     → 平台跳过"对本地自建设备无效的配置快照推送"。sniff 档的
    --               寄存器表来自本地旁听推断, 平台推过来的只会是 193B 空壳
    --   platform  → 平台照常推 ConfigSnapshot(pollpull 档要的就是这个)
    --   manual    → 平台见 manual 不推配置(行为同 sniff: 用户手配档案, 平台
    --               侧不预知具体设备, 靠上报 auto-provision 补建)
    local m = get_mode()
    -- "platform" 是当前 mode 名; "pollpull" 是历史别名 (老 fskv 软切可能返回)
    local onboard = m == "sniff" and "sniff" or (m == "platform" or m == "pollpull") and "platform" or "manual"
    -- deviceId 按文档取 IMEI，取不到报 "unknown"（不报空串：平台校验
    -- gateway_imei，空串和缺字段是两回事）。不一致会被拒 hello
    local dv = MqttUtil.imei(mobile)
    if dv == "" then dv = "unknown" end
    -- ⚠️ 2026-12: 原来 sniff 档的 hello 会带 nodes(调 build_topo 拼)。
    --   老平台协议退役, sniff 不再连平台, build_topo 整段删了 —— 这条分支
    --   没有存在意义。platform 档的"上线"由 node.register + config.report
    --   承担(vkboxlite_link), manual 档按老行为发一帧不带 nodes 的 hello。
    local hello_nodes = nil
    local body_parts = {
        '{"vendor":', MqttUtil.jstr(cfg.PLATFORM_VENDOR),
        ',"model":', MqttUtil.jstr(cfg.PLATFORM_MODEL),
        ',"fwVersion":', MqttUtil.jstr(_G.VERSION or "0.0.0"),
        ',"deviceId":', MqttUtil.jstr(dv),
        ',"topicFormat":', MqttUtil.jstr("v3"),
        ',"onboardingMode":', MqttUtil.jstr(onboard),
    }
    -- 如果有 nodes, 加进 hello payload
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
    -- 记一下"本连接最后一次 hello 成功发送"的时间, 供 R:STAT 排查用。
    -- ⚠️ 2026-12: 原来还有"task_main 30min 周期重发"用它起算 —— 那个
    --   周期重发跟老拓扑一起退役了, 现在只当时间戳。
    S.hello_at = os.time()
    -- ⚠️ 2026-12: hello-nodes 那套(topo_sent_props / topo_ack_props)删了 ——
    --   它只在 hello 带 nodes 时才有内容, 而 sniff 档已经不发 hello 了。
    --   U4 的 ack 过滤只对 sniff 生效(build_items 里 sniff_mode 才看 ack),
    --   manual 档不受影响。
    return true, onboard
end

-- 向平台报到一次 hello, 不进拉取状态机(不等 configSnapshot)。
-- 给手动档用: ctrl 进 poll 档时调, 让平台知道这台网关上线了。平台侧不预知
-- 具体配置, 靠上报 auto-provision 补建设备档案。
-- 失败不回滚切模式 —— 进模式那一刻 MQTT 可能还没连上(set_manual 刚触发
-- 断开重连), 补发由 task_main 的"连接后补发"分支负责
function M.hello()
    if lane() == "platform" then
        -- 新协议没有 hello: 报一次 node.register + config.report 就是"我上线了"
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
    -- 先记账再断开: 让 on_mqtt 的 conack 分支和这里看到的是同一份诉求,
    -- 否则某一轮两边不一致会来回重连
    S.subs = want
    destroy_client()
    M.kick()
    log.info("iot", "subs changed by mode, reconnect: [" .. table.concat(want, " ") .. "]")
end

function task_main()
    S.want_run = true
    while S.want_run and lane() == "manual" do
        -- 拉取状态机要在未连接时也能跑(connecting 态就是等连接), 所以放分支外
        -- 12-fix-6: 推断表多出新地址 → 主动推给前端(用户 2026-10-28
        --   要求: 前端不用手动刷新推断表)。只在用户看着 sniff 面板时推
        --   (前端用 W:INFERWATCH 开关), 没人看就一个字节都不发。
        --   ⚠️ 先问 watch 再取 dirty: 没人看的时候 dirty 必须留着, 等
        --   前端打开面板时一次性推出去(表里可能已经有东西了)。
        --   放在这里而不是收帧协程里: 一次推送要拼几 KB JSON, 放进热
        --   路径就是新的碎片化来源(12-fix-5 的教训)。
        --   ⚠️ 必须放在【连接与否的分支之外】: 推给前端跟 MQTT 连没连
        --   没关系, 平台连不上时前端照样要看到新地址。
        local miw = monmod(false)      -- 没开 sniff 就没有推断表要推, 不为此加载
        if miw and miw.infer_watch() and miw.take_infer_dirty() then
            local push = _G.cmd_push_infer
            if push then pcall(push) end
        end
        if not S.connected then
            if S.hold then
                -- 上传/换配置窗口: 这一轮不试连(见 reset_state 里 hold 的说明)。
                --   已经连上的不动它 —— 稳态连接不制造那 10KB 抖动, 断开反而
                --   会影响用户正在看的平台数据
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
                            -- 堆不足: 清帧缓存 + 强制 GC, 固定等 30s 再试。
                            -- mon.trim_reqs() 不能省: lastReqs 是 mon 的局部表,
                            -- collector.trim_cache() 碰不到它, 少了这句清了
                            -- 缓存照样 OOM, 只是白等 30s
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
                -- 11-27 真机: 没有 SIM / 没注册时 net_ready() 会去问
                --   mobile.csq(), 那一下在设备上要临时占 ~6KB(自己会还)。
                --   60 点 manual 跑着时余量只有 ~16KB, 每 10 秒撞一次 ——
                --   实测跑十几分钟后自己复位一次, 落在 296K 的坏水位上。
                --   这里退避: 10s → 20s → 40s → … 封顶 5 分钟。有卡/有信号
                --   的那一次会走上面的分支并把计数清零, 不影响正常重连速度。
                local tries = (S.noready or 0) + 1
                S.noready = math.min(tries, 6)
                wait_kickable(math.min(10 * 2 ^ (tries - 1), 300) * 1000)
            end
        else
            -- cpu_percent 的忙碌占比: 每轮循环量一次干活耗时(不含 sys.wait),
            -- 攒到发 U3 时算成占比。os.clock() 在本工程里当秒级单调时钟用
            -- (见 bus/mon.lua 的配对超时), 不是 CPU 时间
            local t0 = os.clock()
            -- ⚠️ 12-fix-8 (2026-10-28): 阈值 240 → 200, 因为这条保险丝
            --   【量错了对象】—— 它量的是 collectgarbage("count")(Lua 自己
            --   记的字节数), 不是 Lua 堆池的真实用量。
            --   现场实测(12-fix-8 崩溃日志, 18:28:35):
            --     E/mem memory allocation failed total 307192, used 290368
            --     同时 census lua=213.7KB
            --   池实际用了 283.6KB, count 只报 213.7KB —— 差的那 ~70KB 是
            --   【每个对象的 GC 头 + 池块头】(现场约 1900 个对象, 一个 ~40B)
            --   再加碎片。count 永远看不到这一块。
            --   240 的阈值因此形同虚设: count 停在 213 < 240 → 保险丝一次
            --   都没触发(现场 census gc=0), 垃圾一路堆到池 98.6%, 最后连
            --   协程栈都分配不出来 → "E/user.coroutine.resume not enough
            --   memory" → VM exit → 重启。
            --   换算: 池用量 ≈ count × 1.33。阈值 200KB(count) ≈ 池 266KB
            --   ≈ 87%, 留够连续大块的余地。
            --   ⚠️ 收完垃圾不会【合并】相邻空闲块(LuatOS 分配器不合并),
            --   这条保险丝的作用是"别让池的总用量飘上去", 不是"腾出一块
            --   连续大内存" —— 后者只能靠少占常驻(见 12-fix-8 的
            --   bus/poll / iot/pullcfg 惰性 require)。
            --   10 秒最多一次, 且不在 UART 热路径上(task_main 每秒一轮),
            --   一次全回收几毫秒。
            -- 2026-11-02: 定期 trim_cache + 强制 GC, 防碎片化累积。
            --   现场 297KB/307KB(96.7%)时连 3KB 连续块都分配不出 → VM exit。
            --   每 30 秒清一次帧缓存 + 强制 GC, 把碎片合并成空闲块。
            -- 2026-11-03: 阈值 200 → 180 → 160KB。
            --   180KB 阈值下 bfail 仍=27 次/27 分钟，设备在 215KB 时开始分配失败。
            --   160KB 提前 55KB 触发 GC，给 U4 分配留出更多余量。
            if (os.clock() - (S.gc_at or -1e9)) >= 10 then
                local kb = collectgarbage("count")
                if kb > 160 then
                    collectgarbage("collect")
                    S.gc_at = os.clock()
                    S.gc_trig = (S.gc_trig or 0) + 1
                end
            end
            -- 2026-11-03: 每 15 秒定期 trim_cache + 双次强制 GC, 防碎片化累积。
            --   原 30 秒间隔太长，碎片在 30 秒内已累积到影响分配（bfail=26/22 分钟）。
            --   15 秒减少碎片累积窗口，双次 GC 提高回收率（第一次标记，第二次释放）。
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
            -- U4 始终跑: manual 走用户 pub_topic
            -- idle 模式由 publish() 内部 get_mode() 短路,
            -- collector.dataCache 残留历史数据不应当上送平台
            -- ⚠️ 2026-12: pub_platform / pub_topo 两个闸门删了 —— 老平台的
            --   U1/U2/U3/U5/U6/U7 那一整套(拓扑/keepalive/平台下行)退役,
            --   task_main 现在只管 manual 档的 U4 + U2 meta + U3 资源。
            -- ⚠️ 12-fix-4 (2026-10-28): 节奏统一交给 pubsched。
            --   原来这里是:
            --     local due = false
            --     if c.interval_s > 0 then due = (os.time() - S.last_pub) >= c.interval_s
            --     else due = S.dirty end
            --     if S.dirty then due = true end      ← 这行把 interval_s 架空了
            --   S.dirty 由 collector 每存一个数据点就置位, sniff 档下总线
            --   一直在跑 → 永远脏 → 每秒发一次全量(现场实测 0.8 次/秒)。
            --   现在: 脏只表示"有东西要发", 还要过 30 秒闸门才真发。
            --   interval_s 的兜底重发由 pubsched.due(ch, fallback_s) 负责。
            if pubsched.due("prop", c.interval_s) then publish() end
            -- 把这一轮的干活耗时记进 busy, 区间长度记进 span。span 与 busy
            -- 必须同一轮清零, 否则占比会越算越小
            S.busy_s = (S.busy_s or 0) + (os.clock() - t0)
            S.span_s = (S.span_s or 0) + (os.clock() - t0) + 1.0
            -- U2 元数据帧 (不带 nodes, 走 /sys/thing/gw/info/post/{sn}):
            --   manual 模式也发 (用户需求, 2026-10-13): 触发条件是用户在 W:MQTT
            --   填了连接信息 + MQTT 连上, 发到用户 broker (跟 manual 一样可填,
            --   填 dz.voltkun.com 时平台也收到, 填自家 broker 时平台收不到
            --   也不影响其他功能)
            --   记录 2: 指纹变就发, 跟 sniff/platform 一致; 同时加 c.interval_s
            --   兜底 (默认 2min), 指纹长时间没变也定期重发一次, 跟 U3/U4 共享
            --   idle 模式不发: 切回 idle 设备已退场, 继续发会污染平台档案
            if pub_meta then
                local msig = meta_sig()
                -- ⚠️ 12-fix-4: 指纹变了只是"有东西要发", 还要过 30 秒闸门。
                --   原来 (msig ~= S.meta_sig) 直接就发了 —— 而 csq 摘掉之前
                --   指纹里含 csq, 信号强度一变就发一帧(现场实测每 10~20 秒
                --   一帧, 每次都是 csq 29→27→30→28→26 牵着走)。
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
            -- U3 网关资源上报: manual 也发(与 U2 meta 同闸门, idle 不发)
            if pub_meta and (os.time() - (S.res_at or 0)) >= c.interval_s then
                send_gw_res()
            end

            -- 12-fix-4: 每 30 秒一行结构普查(见 census() 上面的说明)
            if (os.clock() - (S.census_at or -1e9)) >= 30 then
                S.census_at = os.clock()
                local cok, cerr = pcall(census)
                if not cok then log.warn("iot", "census failed: " .. tostring(cerr)) end
            end
            if sys then sys.wait(1000) end
            -- LBS 定位: 30 分钟一次. 避开免费版频率限制(官方 4h-2min 不一致,
            -- 30min 足够稳). lbs_request 失败保留旧 S.lbs (或 nil), 指纹不变
            -- 不会触发发 U2 (成功后指纹变, 自动发)
            if lbsLoc2 and (os.time() - (S.lbs_at or 0)) >= 1800 then
                local r = lbs_request()
                S.lbs_at = os.time()
                if r then S.lbs = r end
            end
            -- ⚠️ 2026-12: 原来这里还有一段 hello 的"连接后补发"(每轮循环
            --   判一次, 给 platform/sniff 档补一帧 hello)。那段代码在
            --   if pub_platform 块里, 跟拓扑一起退役了:
            --     platform 档的"上线"现在是 node.register + config.report
            --       (vkboxlite_link 在连上后自己发);
            --     sniff 档不再连平台;
            --     manual 档的 hello 由 ctrl 进档时那次 iot.hello() 发。
        end
    end
end

function M.init()
    collector.on_update(function()
        -- 12-fix-4: 只置脏, 不直接决定发不发。
        --   原来这里 S.dirty = true, 而 task_main 里 `if S.dirty then due = true end`
        --   直接把它当成"立刻发" —— sniff 档下总线一有流量就永远脏 →
        --   每秒发一次全量数据 → 堆被压碎(现场 2026-10-28 崩溃)。
        --   现在脏归 pubsched, 节奏由 30 秒闸门统一管。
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
    -- 新协议落盘回调: 链路层销毁 client + GC 后调这里, 写 ds_pull 并重启轮询。
    --   只在该档真的要用链路时才加载, manual 档不白占 ~15KB。
    if lane() == "platform" then
        local lk0 = get_link()
        if lk0 then lk0.S.on_apply = platform_on_apply end
    end
    if sys then
        -- 12-fix-8 的 pcall/重启兜底已经收进 lane_loop: 死一轮就清缓存 +
        -- 回收再拉起来, 不再连累整个设备。lane_loop 同时管 platform/manual 两条腿。
        sys.taskInit(lane_loop)
    end
    log.info("iot", "started")
    return true
end

function M.is_running() return S.want_run end

-- 25-fix: 暴露 MQTT 当前连接状态 (S.connected 是 local, 外部读不到)
--   ctrl.lua 在切 platform 档时用它做前置检查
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

-- 分片上传窗口闸门(2026-11-19)。on=true 之后, 没连上时【不再发起新的连接
--   尝试】, 直到 on=false。已经连上的连接不动 —— 稳态连接不制造抖动, 而且
--   用户可能正看着平台数据。
--   为什么要这个: 试连一次占 ~10KB Lua + 30KB sys, 失败再还回去, 空闲水位
--   因此在 279K/289K 之间来回跳; 60 点上传本来就贴着天花板, 撞上就少 10KB。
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
        -- 上传窗口一开就把 client 收掉, 【包括已经连上的那条】。
        --   理由: 连接态本身也常驻 ~10KB Lua(LuatOS 的 mqtt 客户端 + 订阅表),
        --   60 点上传贴着天花板, 这 10KB 就是"第 3 片 rx 丢弃 / CFINISH
        --   not enough memory"的那 10KB。代价是保存这几秒平台掉线, 保存
        --   本来就会重启轮询, 连回来由 backoff 自己接管, 上报数据在 pubsched
        --   里排着不会丢。destroy_client 自己会 GC, 但上层 make_room 还会再收
        --   两轮 —— 所以调用点放在 make_room 之前(见 svc/cmd.lua W:CBEGIN)
        destroy_client()
    else
        -- 放开: 只叫醒 wait_kickable, 下一轮就会重新连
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
    -- 未建连时按当前档次兜底算一份, 与 try_connect 同源, 否则这几行在
    -- 建连前是空的, 而 CONACK 0x05 时现场最需要看的正是 clientId/user/pub/sub
    local prof = mqttcfg.profile(device_id())
    local s = {
        want_run = S.want_run,
        connected = S.connected,
        subscribed = S.subscribed,
        device_id = S.device_id,
        client_id = S.client_id or (c.client_id ~= "" and c.client_id or default_client_id(device_id())),
        user = S.user or ((prof and prof.user ~= "" and prof.user) or device_id()),
        -- ⚠️ 这里必须判【非空】而不是用 or: Lua 里 "" 是 truthy!
        --   切档(manual→sniff)时 set_manual 会 kick 重连, 重连完成前 S.sub/S.pub
        --   还是旧档位的值(手动档没配 topic 时就是空串), 用 or 会宁可空串也不
        --   回退到 profile 现算的当前档位值 → 前端"生效订阅"显示"未连接",
        --   而"生效发布"走 pub_topics(profile 直算)是对的, 两栏自相矛盾
        --   (2026-10 用户实测报出)
        pub = (S.pub and S.pub ~= "") and S.pub or (prof and prof.pub),
        sub = (S.sub and S.sub ~= "") and S.sub or (prof and prof.sub),
        -- 32-fix: 设备实际发送的 topic 列表 (平台档带 -N 后缀). 前端只显示
        --   这个, 不做本地构造. 老设备 (无 pub_topics 字段) 时为 nil, 前端
        --   会回退到 s.pub
        pub_topics = prof and prof.pub_topics,
        -- 32-fix: 设备实际发送的 topic 列表 (平台档带 -N 后缀). 前端只显示
        --   这个, 不做本地构造. 老设备 (无 pub_topics 字段) 时为 nil, 前端
        --   会回退到 s.pub
        -- 实际订阅清单 (2026-10): 前端原来自己拼 D2n 那条, 显示的是模板
        --   ".../{sn}-N"(N 是从机序号占位符), 设备实际订的是 ".../{sn}-1"
        --   (多从机展开成 -1..-K)。现场照着模板订阅是收不到的, 所以把
        --   build_subs() 的真实清单报上来, 前端照实显示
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
        -- 12-fix-4: 上报调度状态 —— 每个通道: 脏没脏 / 发了几次 /
        --   被闸门挡了多少次 / 距上次发送多少秒。前端和现场排查都靠它
        --   判断"上报是不是被 30 秒闸门挡住了"。
        -- ⚠️ 2026-12: 这个键原来也叫 "pub", 和上面那个"生效发布 topic"撞了 ——
        --   Lua 表构造子里重复键【后者覆盖前者】, 于是 s.pub 变成调度表,
        --   前端 mqtt.js 的 (s.pub ? [s.pub] : []) 兜底就把一张表当 topic 显示。
        --   改名 pub_sched, topic 那个键原样保留。
        pub_sched = pubsched.status(),
        last_pub = S.last_pub,
        last_err = S.last_err,
        reject_reason = S.reject_reason,
        -- 平台主动下发、刚落地的配置。挂在 5s 轮询的 R:STAT 上：
        -- R:PULLCFG 只在用户点「拉取配置」时才查，等不到这里的通知。
        -- push_n/push_err/push_seen 是"设备被平台改过"的事实记录，
        -- autosaved 让前端知道这次改动已经落盘，不用再提示去保存
        push_n = S.push_n,
        push_seen = S.pull.seen,
        push_err = S.push_err,
        autosaved = S.autosaved,
        autosave_at = S.autosave_at,
        autosave_regs = S.autosave_regs,
        sn = _G.get_device_sn and tostring(_G.get_device_sn()) or nil,
        heap = (function() local a, b = heap_info(); return { total = a, used = b } end)(),
        -- 12-fix-2: 真·Lua 堆水位 (KB)。heap 那份是 rtos.meminfo("sys") 的
        --   【系统内存】, 和 Lua 堆差 3 倍 (同刻 sys 报 67KB/198KB, 这里
        --   ~200KB), 判断"Lua 堆还剩多少"只能看这个字段。
        --   替代原来 build_nodes 里每秒打两行的 "mem bn ..." 插桩 ——
        --   R:STAT 是人工查看路径, 在这里读一次零常态开销。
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
