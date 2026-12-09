--[[
svc/probe.lua —— 轻量诊断: 不加载 svc/cmd 就能应答的几条

为什么单独一个模块(2026-12-04):
  svc/cmd 编译进堆要 42KB 源码(堆里约 19KB), 而 platform 档的池子本来就紧
  (307192 字节, 真机实测已用 26xKB)。现场随便发一条指令就把命令层拉进来,
  之后"还剩多少连续空间"这件事就没法量了 —— 而它恰恰是 platform 档的命门
  (60 点下发的 11KB 报文进不来)。所以这几条诊断走【不依赖命令层】的路。

命令:
  R:MEM          内存口径(与 svc/cmd.lua 的 R:MEM 同格式, 前端/工具都能认)
  R:STAT         状态(与 svc/cmd.lua 的 R:STAT 同形: mode/data/guard/mqtt)
  R:BIND         平台绑定状态($vkbox/v1)
  R:BOOTMODE     开机默认模式(ds_sys.boot_mode) —— 与命令层同格式
  W:CLRPULL      清空平台槽(ds_pull)
  W:BOOTMODE=x   设开机默认模式(+其他档联动清槽, 与命令层同一份实现)
  W:MODE=x       切档(manual/platform/sniff/idle) —— 与命令层同语义/同应答
  W:RESERVE=<n>  占住/放掉一块【连续】空间(n=0 = 放掉)—— 见 link 的预留块

⚠️ 为什么要顶替命令层(2026-12-04 真机):
  60 点配置一落盘, 池子的常驻就涨 25KB(poll 的 lastCfg + collector 的 60 个点
  + 帧环), 最大连续块从 14336 掉到 10240 —— 而 svc/cmd 的【源码】就 42KB,
  那个状态下它【永远加载不进去】(空闲总共才 30~48KB, 还是碎的)。
  后果: 设备变成"控制台失联"—— 前端连不上、状态读不到。
  所以这几条读命令 + 清槽命令走【不依赖命令层】的路: 它们要用到的模块
  (ctrl/collector/guard/iot/cfg)本来就常驻, 拼一份状态不额外占什么。
  命令层加载之后这些命令仍然归命令层管(它给得更全)—— 见 main.lua 的分派。

⚠️ R:MEM 的副作用(要知道再用): 试分配成功后立刻丢掉回收, 但那块空间会
  变成池里的一个空洞, 后面的大块申请可能就借着它成功了。所以 "查一次内存
  设备反而变好" 不是错觉 —— 现场别拿 R:MEM 的数字当"没动过"的基线。
]]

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

-- 试分配阶梯, 量【最大连续块】。
--   为什么是"最大连续块"而不是总量: LuatOS 的分配器不合并相邻空闲块 ——
--   池里空闲 46KB 但都是碎块, 11KB 一块都拿不到(真机 2026-12-04 的
--   "E/mem ... alloc 10308" 就是这么来的)。
--   阶梯从大到小试: 第一个成功的就是上限(再往下试没意义 —— 刚放掉的那块
--   本身就是空的, 量出来的是"我自己占着"的假数字)。从大到小还有一个好处:
--   只留一个空洞, 不会像从小到大那样把池子打出一串碎洞。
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

-- 与 svc/cmd.lua 的 R:MEM 同口径: mode 放最前(log 只打应答前 80 字节),
--   lua 池报字节原样, sys 池报 KB(系统池从来不是判据)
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

-- W:RESERVE=<n>: 占住/放掉预留块(实验用; 真正的预留块由 link 管, 这里只是
--   把它的接口打开给现场试)
function M.reserve(n)
    local okl, lk = pcall(require, "iot/vkboxlite_link")
    if not okl or not lk or type(lk.reserve_cmd) ~= "function" then
        return "RET:RESERVE=FAIL:no link"
    end
    return lk.reserve_cmd(n)
end

-- R:STAT: 与 svc/cmd.lua 的 R:STAT 同形(mode/data/guard/mqtt 四段)。
--   为什么能在【不加载命令层】的情况下拼出来: 这四段要的模块
--   (bus/ctrl / data/collector / svc/guard / iot/iot)本来就常驻在 platform
--   档里, 拼一份状态不额外占什么 —— 而命令层在那个池子状态下根本进不来。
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

-- R:MODE: 运行模式快照。与 svc/cmd.lua 的 R:MODE 同源(都取 ctrl.status())。
--   2026-12-09: 前端每秒轮询的就是这条 —— 放进轻量层之后, idle/manual 档
--   光看模式不会再触发加载 69KB 的命令层; platform 档更是只能走这条
--   (那个档命令层必须让出内存, 见 main.lua free_cmd)。
function M.mode()
    local okc, ctrl = pcall(require, "bus/ctrl")
    if not okc or not ctrl or type(ctrl.status) ~= "function" then
        return "RET:FAIL:MODE:no ctrl"
    end
    local ok, m = pcall(ctrl.status)
    if not ok or not m then return "RET:FAIL:MODE:" .. tostring(m) end
    return "RET:MODE=" .. j(m)
end

-- W:PULLCFG / R:PULLCFG: platform 档的「重新上报」。platform 档不加载命令层,
--   前端这个按钮必须能走轻量层(iot.pull_start 就是 request_report, 不需要 cmd)。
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

-- R:BIND: 平台绑定状态($vkbox/v1), 与 svc/cmd.lua 的 R:BIND 同源
function M.bind()
    local okl, lk = pcall(require, "iot/vkboxlite_link")
    if not okl or not lk or type(lk.status) ~= "function" then
        return "RET:FAIL:BIND:no module"
    end
    local ok, st = pcall(lk.status)
    if not ok then return "RET:FAIL:BIND:" .. tostring(st) end
    return "RET:BIND=" .. j(st)
end

-- W:CLRPULL: 清空平台槽(ds_pull)。跟 svc/cmd.lua 的同名命令同一套存储操作,
--   区别只是这里不经过命令层 —— 60 点配置落盘后命令层进不来, 而"把平台
--   槽清回干净状态"(复测/切档前)必须还能做。
function M.clr_pull()
    local okc, cfgstore = pcall(require, "cfg")
    if not okc or not cfgstore or type(cfgstore.clear_pull) ~= "function" then
        return "RET:FAIL:CLRPULL:cfgstore 不可用"
    end
    -- ⚠️ pcall 多返回一层: (pcall成功, ret1, ret2, ret3)
    --   clear_pull 返回 (ok, err, wrote) —— wrote = 是否真的清掉了东西
    --   (槽本来就是空的时候是 false, 不能报"已清空"骗用户)。
    local pok, r1, r2, r3 = pcall(cfgstore.clear_pull)
    if not pok then return "RET:FAIL:CLRPULL:" .. tostring(r1) end
    if not r1 then return "RET:FAIL:CLRPULL:" .. tostring(r2) end
    return "RET:CLRPULL=OK;cleared:" .. (r3 and "platform 配置" or "(本来就是空的)")
end

-- W:CFG=<json>: 把一份配置写进【手动槽 ds_poll】(设备自己的采集面)。
--   为什么要在轻量层做(2026-12-04):
--     平台下发 60 点之前, 设备得先"声明"自己有哪 60 个点, 平台接管时才会
--     takenOver=60 并触发下发(死循环见 iot.lua 的 declared_rows 注释)。
--     而 svc/cmd 的源码 42KB, 在 platform 档的池子里常常加载不进去 ——
--     这条必须不依赖命令层。
--   只写手动槽: 平台下发的点表落在【平台槽 ds_pull】(那是平台的副本),
--     手动槽这份是"设备自己有什么"的声明, 两边各一份, 互不覆盖。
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
    -- ⚠️ 落盘前必须【腾水】(同 svc/cmd.lua 的 make_room): 这条路的对面是
    --   60 点的表, 而落盘本身还要连续块(shard.join 一次 ~4KB)+ 归一化表
    --   (~12KB)+ 解码缓存。不腾水的话池子会被顶到 29xKB, 落盘中途直接
    --   "not enough memory"(真机 2026-12-07: 第一次写就撞这个)。
    M.make_room()
    local pok, a1, a2 = pcall(cfgstore.save_poll_norm, n)
    if not pok then return "RET:FAIL:CFG:" .. tostring(a1) end
    if not a1 then return "RET:FAIL:CFG:" .. tostring(a2) end
    -- 写完把解码缓存放掉(纯缓存, fskv 内容没动) —— 平台槽/手动槽的解码
    --   表留在堆上, 后面的下发就放不下了
    if cfgstore.drop_cache then pcall(cfgstore.drop_cache) end
    M.make_room()
    -- ⚠️ 2026-12-07(用户定的方向): 保存后软重启一次 —— 口径必须和 svc/apply
    --   那条一样。这条轻量路在命令层进不来时就是唯一的手动保存入口, 不能
    --   "存了不重启"(那样池子还是碎的, 下一次保存照样撞)。
    --   复用 svc/apply 的 reboot_now(boot_mode 跟随 + fskv.save + rtos.reboot),
    --   不在这里另写一份。应答先返回, 延迟 1.5s 让串口把这条写完。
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

-- 腾水: 放掉【纯引用】的那几块(不收到 GC 就等于没放)
--   - 配置解码缓存(cfg.lua): 整份配置的解码表 + 各分片原始 JSON, 60 行十几 KB
--   - 采集缓存(collector): 值/dtype/conf + 帧环
--   - 轮询(如果真在跑): 寄存器表 + 合并计划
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

-- 2026-12-07: R:BOOTMODE / W:BOOTMODE / W:MODE —— 为什么这三条也要在轻量层
--
--   真机量到的: platform 档 60 点在跑时, 池子常驻 27xKB / 307KB, 最大连续块
--   只剩 8~9KB —— 而 svc/cmd 的【源码】42KB, 那个状态下它永远加载不进来。
--   于是 W:MODE(切回 idle 放开总线) / W:BOOTMODE(设开机档) / R:BOOTMODE
--   (查开机档) 全部发不动, 设备看起来像"锁死在 platform 档"。
--   这三条要用的 ctrl / cfg 本来就常驻, 拼一份应答不额外占什么, 所以走这条路。
--
--   语义与 svc/cmd.lua 的同名命令完全一致(切档都走 ctrl.switch_mode, 设档都走
--   cfg.set_boot_mode, 应答同形), 命令层加载后仍然归命令层管(见 main.lua 分派)。
--
-- ⚠️ 2026-12-07 用户定的口径: 切档【不写】boot_mode —— 开机默认模式只由
--   W:BOOTMODE 单独设, "运行 A、开机 B" 照旧可用。跟随只发生在【保存配置那一刻】
--   (svc/apply.lua 的 reboot_now)。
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
    -- ⚠️ pcall 多返回一层: (成功, ok, err, cleared)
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
    -- ⚠️ 必须 pcall: switch_mode 里会停轮询/连 MQTT, 抛出来的话这里不接住
    --   整条控制台任务就断了(接下来连 R:MEM 都没人应)
    local pok, ok1, msg, cleared, notcleared = pcall(ctrl.switch_mode, v)
    if not pok then return "RET:FAIL:MODE:" .. tostring(ok1) end
    if not ok1 then return "RET:FAIL:MODE:" .. tostring(msg) end
    -- 与 svc/cmd.lua 的 mode_seg 同一套拼法: 段内 ';' 换空格(前端按 ';' 分段、
    --   段内按第一个 ':' 拆键值), 段间用 ';'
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
