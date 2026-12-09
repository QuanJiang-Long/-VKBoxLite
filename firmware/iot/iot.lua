local util = require "util"
local cfg = require "core/config"
local log = util.log()

local sys = util.get("sys")
local rtos = util.try("rtos")
-- ⚠️ 2026-12-03: 手动档的实现搬到 iot/manual.lua, 那边才需要
--   lbsLoc2 / MqttUtil / mqtt / mobile / json 这些。platform 档不背它们
--   (lbsLoc2 的 _G 注册、util/mqtt_util 都在 manual.lua 里了)。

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

-- ⚠️ 2026-12-03: 手动档的实现搬到 iot/manual.lua, 这里惰性加载。
--   为什么: 手动档那套(U4 上报 / U2 meta / U3 资源 / MQTT 连接订阅 / hello)
--   跟 platform 档完全无关, 但代码一直挤在 iot.lua 里 —— platform 档于是
--   也要背手动档的字节码。真机实测(2026-12-03, Air780EP):
--     platform 档常驻 lua 296280/307192, 最大连续块只剩 3KB
--     -> mqtt.create 那次 ~15KB 的大申请失败 -> "E/mem memory allocation failed"
--     -> Lua VM 退出 -> 切 platform 档设备直接重启(同内存下手动档没事)
--   拆开之后 platform 档不再背这份代码, 池子尾巴变大, 最大连续块才够用。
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

-- 2026-12-03: 手动档搬到 iot/manual.lua, util/mqtt_util 这边用不到了
-- (manual.lua 自己 require 它)。


-- ⚠️ 12-fix-7 (2026-10-28): U4 降级分包的每包点数。
--   2026-12-03: 跟手动档的实现一起搬到 iot/manual.lua 了(U4 是手动档的活)。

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

-- node.register 要报给平台的【采集面点位】。
-- ⚠️ 2026-12-04: 这里原来直接用 active_cfg() —— 在 platform 档它读的是
--   【平台槽 ds_pull】, 于是形成了死循环:
--     平台槽空(还没下发过) → 设备报 rows=0 → 平台接管时 takenOver=0
--     → 平台【不触发下发】 → 平台槽一直空 → 设备一直报 0
--   真机实测: POST /devcom/config-sync/nodes/nk-1/takeover 返回
--   {"takenOver":0,"identifiers":[]}, 没有 publish 字段 —— 平台根本没推。
--   平台要先看到这台设备"有哪 60 个点"才会接管并下发。
-- 现在: 平台槽有就用平台的(那是平台自己给的), 没有就报【设备自己的采集面】
--   (ds_poll —— 用户手配的那份)。两者一致时没有差别。
-- ⚠️ 2026-12-07 真机: 开机那一刻 poll 还没起来(active_cfg() 是空的), 而
--   注册报文恰恰是在 poll 起来【之前】备好的 —— 只看 active_cfg/ds_poll
--   就会报 rows=0(真机 15:35:56.641 / 15:58:02.774 两次都是 `rows=0`,
--   而那时 ds_pull 里 60 行明明在)。所以先读 ds_pull。
--   ⚠️ 不能用 get_mode() 当门槛: 备报文发生在 switch_mode 完成【之前】,
--   那时 ctrl 记的还是 idle(v15 试过, 照样 rows=0)。
--   这份报文只在 platform 腿才发(手动档不发 node.register), 所以"ds_pull
--   有行就用它"不会串到手动档。
local function declared_rows()
    -- ⚠️ 2026-12-07 真机: 落盘之后链路层会把注册报文作废、下一拍重造 ——
    --   而那一刻 cfg 的解码缓存【刚落盘就被放掉】, 走 load_pull() 等于冷解
    --   一遍(60 行 ≈ 20KB+), 再加 8KB 报文就是 30KB, 真机每 30 秒重试都失败
    --   (`node.register 报文备制失败(30s 后再试): not enough memory`)。
    --   poll 手里本来就攥着正在轮询的那份行(落盘那条路是把归一化表直接交给
    --   它的), 问它要【零分配】, 而且那才是"设备实际在采什么"。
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
    -- ⚠️ 2026-12-03: 这里【不能】`S = {...}` 换一张新表。
    --   iot/manual.lua 在加载时抓住了这张表的引用(S = shared.S),
    --   换表之后手动档写的是一张没人看的旧表 —— 状态全丢(连接状态、上报计数、
    --   脏标记全是死的)。现在【就地清空再填】: 表还是那张表, 两边都看得见。
    for k in pairs(S) do S[k] = nil end
    local fresh = {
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
    for k, v in pairs(fresh) do S[k] = v end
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

-- 2026-12-04: 这里原来有个 get_topic() 拼老平台的 /sys/thing/gw/config/get/{sn},
--   全仓库零调用(老协议摘掉后就死了), 一并删掉。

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
    -- ⚠️ 2026-12-07 真机(第二次下发): 走到这里时池子已经很紧 ——
    --   设备带着 60 点真实数据轮询了三分半, used 285688/307192, 最大连续块
    --   连 1184B 都没有, 落盘里的 join_parts 一失败就是【Lua VM exit】
    --   (不是能 pcall 的 Lua 错误)。所以落盘前把这趟用不上的全放掉:
    --   ① 采集缓存: poll.stop() 只清 poll 自己那份, dataCache 那 60 行 + id 串
    --      一直没人清(ctrl 的注释里写着这条漏)—— 只有 mon.stop() 会清;
    --   ② 配置解码缓存: base 只要标量, 改走 load_pull_head() 只解 header,
    --      整份解码表(60 行 ≈ 24KB)随后直接放掉。
    local okc, collector = pcall(require, "data/collector")
    if okc and collector and collector.clear_all then pcall(collector.clear_all) end
    local base = (cfgstore.load_pull_head and cfgstore.load_pull_head()) or nil
    if cfgstore.drop_cache then pcall(cfgstore.drop_cache) end
    collectgarbage("collect")
    collectgarbage("collect")
    local codec = get_codec()
    if not codec then return false, "vkboxlite 编解码不可用" end
    local pc = codec.to_poll(parsed, base or {})
    -- ⚠️ 2026-12-04: 这里原来 require "svc/cmd" 再取 commit_config ——
    --   等于在"内存最紧的一秒"现拉 69KB 的命令层进来(真机实测: 60 点报文
    --   11KB + 点表 12KB + JSON 5KB 已经要 28KB 连续, 池子只剩 27KB)。
    --   提交那条路单独在 svc/apply.lua, 只占几 KB, 平台下发不再惊动命令层。
    local okcmd, apmod = pcall(require, "svc/apply")
    if not okcmd or not apmod or not apmod.commit then
        return false, "svc/apply 不可用: " .. tostring(apmod)
    end
    local ok, err = apmod.commit(pc)
    if not ok then return false, tostring(err) end
    -- ⚠️ 2026-12-07: 落盘之后采集面变了, 链路层缓存的那份 node.register
    --   立刻作废, 并让下一拍重造+重发 —— 否则平台看到的还是落盘前那份
    --   (真机: 落盘 60 点之后设备仍在报 rows=0)。
    local lk2 = get_link()
    if lk2 and lk2.invalidate_node_register then pcall(lk2.invalidate_node_register) end
    S.registered = false
    S.reg_try_at = 0
    -- ⚠️ 2026-12-08 实测改正: actualRevision 报【我们自己的内容版本】。
    --   之前这里报 parsed.baseRevision(平台上一次的基线), 那个数字永远不变,
    --   平台侧 revision 就跟不上内容的变化。
    --   平台实际怎么用它(PC 实测): 它的下一次 config.apply 会把这个数当
    --   baseRevision 发回来, 而"是否同步"只看 config.report 的 appliedVersion
    --   和它的 desiredVersion 是否相等。所以这里给内容哈希最合理。
    local rev = 0
    if codec and codec.revision then
        local okr, rv = pcall(codec.revision, pc.regs or {})
        if okr and rv then rev = tonumber(rv) or 0 end
    end
    return true, nil, rev
end

-- platform 档 1 秒巡检: 连上后先补一发, 之后按 interval_s 节奏发 telemetry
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
    -- 连上平台后报一次【节点清单】(node.register):
    --   平台据此知道这台设备挂在哪个节点下(nodeKey)、有哪些点,
    --   之后才会把配置下发过来。
    -- ⚠️ 2026-12-07: 这里原来嵌在"plat_conn 刚置 true"的那一次里 ——
    --   一次性。启动瞬间第一次 tick 正好赶上分配失败(池子被预留块占着,
    --   "alloc 8101"), 于是这一发永远丢了 → 平台看不到点表 → 接管时
    --   takenOver=0 → 平台【不下发】(死循环)。改成"没报成功就一直报"。
    if not S.registered then
        local codec = get_codec()
        if codec then
            -- 就绪判据问链路层的缓存(node_register_ready), 不用 S 里的标志:
            --   iot.start() 会 reset_state() 清空 S —— v11 真机就是这么丢的
            --   (0.66s 报文备好, 0.77s 被清, tick 每 30 秒重造一次、次次失败,
            --   报文一次都没发出去)。
            local ready = lk.node_register_ready and lk.node_register_ready()
            if not ready then
                -- ⚠️ 2026-12-07 v19 真机: 平台 config.apply 落盘后, 这一段会在"重启前
                --   那一拍"再试造一次, 必然 not enough memory(池子还没被重启清洗),
                --   而两三秒后设备就软重启了 —— 开机那次是干净池子, 一次就备好。
                --   所以【已经置位重启】时不再试, 省掉一条吓人的 W: 日志, 也省掉
                --   一次把池子再啃一块的失败分配。用 package.loaded 查: 平台档
                --   本来就 require 过 svc/apply, 这里不能为了一句话把它拉进来。
                local armed = false
                local ap = package.loaded["svc/apply"]
                if ap and ap.reboot_armed then
                    local oka, v = pcall(ap.reboot_armed)
                    armed = (oka and v) or false
                end
                if armed then
                    -- 等软重启, 这一拍什么都不做
                else
                    -- 报文没备好(开机那次失败/配置是后写的): 每 30 秒重试造一次。
                    --   造一次要 ~30KB 零散分配(解码 24KB + 整帧 8KB), 绝不能每拍
                    --   都试 —— 每失败一次就把池子啃掉一块。
                    local t = (os.time and os.time()) or 0
                    -- 时钟没对(2000 年)就别签 —— 签出来平台判 INVALID_MESSAGE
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
                -- ⚠️ 2026-12-08: 缓存的那份是【开机 0.73s】造的, 那时还没对时,
                --   信封里的 issuedAt 差 27 年 -> 平台 INVALID_MESSAGE, 而且
                --   "重试只重发缓存"会让它一直死到重启。这里收到 stale 就现造
                --   一份(此刻钟已对, rows 走 declared_rows 零分配)。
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

-- 单协程管两条腿: platform 走新链路, manual 走 iot/manual.lua 里的 task_main。
-- 切档时 ctrl 会改 S.cur, 这里 1 秒内自然发现并换腿。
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
            -- 手动档的实现在 iot/manual.lua(惰性加载): platform 档不背这份代码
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

-- ===== 给 iot/manual.lua 用的共享件 =====
-- 手动档模块用同一张状态表 S(两边写都看得见), 外加几个共用的小函数。
-- 放在这里是因为 _shared 里装的是函数引用, 必须在这些函数【定义之后】建表。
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
    -- 手动档的 client(如果还连着)收掉。注意【不主动加载】manual.lua ——
    --   平台档不该为了"看一眼有没有旧连接"把手动档那 25KB 拉进常驻堆。
    --   手动档跑过才有 manual_mod, 那才可能有 client。
    if manual_mod and manual_mod.destroy_client then manual_mod.destroy_client() end
    S.backoff = 1
    S.kick_flag = true
    if mode == "platform" then
        -- 进 platform: 先把旧 client 收掉(省 ~20KB), 链路由 lane_loop 起来
        collectgarbage("collect")
        -- ⚠️ 2026-12-07: 趁池子还干净(刚开机那会儿空闲一百多 KB)把
        --   node.register 的报文【造好缓存起来】。连上之后的每一拍只重发缓存
        --   里那一份, 不再有大块分配 —— 原来每次现造(28KB 左右的零散分配),
        --   启动瞬间分配不够就每拍重试一次、每重试一次把池子啃一块, 越试越糟。
        local lkp = get_link()
        -- ⚠️ 2026-12-08: 开机 0.7s 时 RTC 还在 2000-01-01(NTP 2.3s 才对时),
        --   这时签出来的信封 issuedAt/expiresAt 差 27 年, 平台直接判 INVALID_MESSAGE
        --   (真机日志: pub request 8301B t=850015944s前)。宁可不签, 等连上
        --   (那时钟已经对了)由 tick 现签一份 —— 那时池子也还有几十 KB。
        if lkp and ((os.time and os.time()) or 0) < 1600000000 then
            log.info("iot", "时钟还没对(2000 年): node.register 留到连上再签")
            lkp = nil
        end
        if lkp and type(lkp.prepare_node_register) == "function" then
            local codecp = get_codec()
            if codecp then
                local rowsp = declared_rows()
                -- ⚠️ 2026-12-07: 这段必须 pcall —— v10 在真机上它抛了异常,
                --   被 ctrl 的 pcall 整个吞掉, 连下面的 "lane -> " 日志都没打,
                --   线上看不出任何线索(注册报文没备好, 平台只看到 rows=0)。
                local pok, okp, errp = pcall(lkp.prepare_node_register, rowsp,
                    codecp.revision(rowsp))
                if pok and okp then
                    log.info("iot", "node.register 报文已备好 rows=" .. tostring(#rowsp))
                    -- 造完就把配置解码缓存放掉(纯缓存, 24KB 左右), 给连上后的
                    --   第一拍和下行报文腾地方
                    pcall(function() if cfgstore.drop_cache then cfgstore.drop_cache() end end)
                else
                    local why = pok and tostring(errp) or tostring(okp)
                    log.warn("iot", "node.register 报文备制失败(连上后再试): " .. why ..
                        " rows=" .. tostring(#rowsp))
                end
            end
        end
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
        -- 2026-12-09 真机: 进 platform 必须先把命令层卸掉(69KB), 否则
        --   mqtt.create 要 10.2KB 连续块时池里只剩 2KB → 无限 reconnect: nil。
        if _G.vkbox_free_cmd then pcall(_G.vkbox_free_cmd, "platform") end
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
        -- ⚠️ 2026-12-07: 用 declared_rows() 而不是 active_cfg(): 平台档
        --   active_cfg 读的是平台槽(常常空), 拿它去发就成了 rows=0 的空清单,
        --   还会把缓存里那份好的覆盖掉。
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

-- 单测钩子: 手动档的 U4 降级分包切法(在 iot/manual.lua 里, 这里按需加载)
M._test_split_points = function(pts, chunk)
    local mn = get_manual()
    return mn and mn._test_split_points(pts, chunk) or nil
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
        -- ⚠️ 2026-12-03: build_subs 搬去 iot/manual.lua 了。这里【不主动加载】
        --   手动档模块 —— platform 档不该为了 R:STAT 一次把 25KB 拉进常驻堆。
        --   手动档跑过(manual_mod 已加载)才有清单可报, 否则空表。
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
