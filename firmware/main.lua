--[[
main.lua - 启动编排
顺序: guard(看门狗地基) -> sn(产线优先) -> 协议/数据/配置 -> 485(idle) -> MQTT -> cmd(前端)
注意: 一行只写一个 require, 同行绝不再出现引号字符串(Luatools 静态扫描贪婪匹配)
      绝不要拼 package.path (LuatOS 里是 nil, 拼了 VM 启动即崩)
]]

PROJECT = "VKBoxLite"
VERSION = "1.0.2"
BUILD_ID = "2026-12-09-vkbox-v24"
-- 发布版开关: true=发布, false=开发。改 lua/_build_flag.lua 即可切版本。
_G.BUILD_RELEASE = require "_build_flag"
_G.DEBUG = not _G.BUILD_RELEASE

local _raw_require = require
local _pkg_ok = (type(package) == "table" and type(package.loaded) == "table")
local _req_miss = {}
-- 自定义 require: 子目录 fallback (bus/mbus → mbus) + 缓存, 防无限重试
-- 任意 require 成功(即使 chunk 返回 nil)都缓存成 true, 否则二次 require
-- 走 pcall → fallback → 报 "module not found" (踩过: probe_exmodbus 不
-- return 时第二次 require 同名模块崩)
require = function(name)
    if type(name) ~= "string" then return _raw_require(name) end
    local sub, base = string.match(name, "^([%a_][%w_]*)/([%a_][%w_]*)$")
    if not sub then return _raw_require(name) end
    if _pkg_ok and package.loaded[name] ~= nil then return package.loaded[name] end
    if _req_miss[name] then return _raw_require(name) end
    local ok, m = pcall(_raw_require, name)
    if ok then
        if _pkg_ok and package.loaded[name] == nil then
            package.loaded[name] = (m == nil) and true or m
        end
        return m
    end
    local ok2, m2 = pcall(_raw_require, base)
    if ok2 then
        if _pkg_ok and package.loaded[name] == nil then
            package.loaded[name] = (m2 == nil) and true or m2
        end
        return m2
    end
    _req_miss[name] = true
    error(string.format("module %q not found", name), 2)
end

local util = require "util"
local sys = util.get("sys")
local log = util.log()
-- ⚠️ 2026-12-04: 这里原来 require "bus/mbus" 只为了一个 DE_PIN 常量,
--   却让 platform/manual 档开机就白背 12KB(CRC 表 + Modbus 编解码)。
--   bus/poll、bus/mon 自己会 require, 所以这里改拿 core/config 的常量。
local config = require "core/config"

-- V2 日志优化 (2026-11-06): 单行化 + 耗时 + 堆 + R:BOOT 快照
local _t0 = os.clock()
local _t, _n = _t0, 0
local BOOT_LINES = {}

local function mod(name, ok, m, extra, skip)
    _n = _n + 1
    local now = os.clock()
    local res
    if not ok then
        res = "FAIL"
    elseif skip then
        res = "SKIP"
    else
        res = "OK  "
    end
    local line = string.format("%d. %-16s %s %5dms lua=%3dK %s",
        _n, name, res, math.floor((now - _t) * 1000),
        math.floor(collectgarbage("count")), extra or "")
    _t = now
    log.info("boot", line)
    BOOT_LINES[#BOOT_LINES + 1] = line
    if not ok then log.error("boot", "  " .. name .. " -> " .. tostring(m)) end
    return m
end

log.info("boot", "===== VKBoxLite v" .. VERSION .. " (" .. BUILD_ID .. ")  Air780EP =====")

-- stage 1: 看门狗 (地基)
local ok, guard = pcall(require, "svc/guard")
guard = mod("guard", ok, guard, "wdt 由 AON 托管")
if guard then pcall(guard.init) end

-- stage 2: SN (产线优先)
-- ⚠️ 2026-12-01: init 必须在打这行之前跑。原来 state() 在 init 之前求值, 哪怕
--   fskv 里 SN 好好的, 这行也永远打 "empty" —— 现场(和排查时)会把它读成
--   "SN 丢了", 白怀疑一遍产线数据。现在先 init 再打, 打出来的就是真实状态。
local ok, snc = pcall(require, "sn/sn")
if snc then pcall(snc.init) end
snc = mod("sn", ok, snc,
    snc and snc.state() == "ready" and ("sn=" .. tostring(_G.get_device_sn())) or "empty")
if snc then
    pcall(snc.identity_init)
    if type(snc.on_change) == "function" then
        pcall(snc.on_change, function(sn, state)
            if state ~= "ready" or sn == nil then return end
            local okm, mgr = pcall(require, "iot/iot")
            if not okm or not mgr then return end
            if type(mgr.is_running) == "function" and mgr.is_running() then return end
            local ok2, err2 = pcall(mgr.start)
            if ok2 then
                log.info("main", "SN burned, MQTT auto-started, id=" .. tostring(sn))
            else
                log.warn("main", "MQTT auto-start fail: " .. tostring(err2))
            end
        end)
    end
end

-- stage 3: 协议/数据/配置
local ok, collector = pcall(require, "data/collector")
collector = mod("data+cfg", ok, collector, "maxregs=" .. (config.MAX_REGS or "?"))
local ok, cfgstore = pcall(require, "cfg")
cfgstore = mod("cfg", ok, cfgstore, nil)

-- stage 4: 485 子系统 (默认 idle)
-- ⚠️ 2026-11-19: bus/mon(嗅探, 23.3KB 源码 / 约 23KB 常驻堆) 不再无条件 require。
--   manual/platform 档从头到尾不碰嗅探, 白背这 23KB 正是 60 点配置存不进/读不回的
--   直接原因(manual 基线 287K, 60 行配置要 20K+)。现在由 bus/ctrl 在真正进 sniff
--   档时惰性加载(ctrl.monmod), 这里只在【开机直进 sniff】时补一次加载 + 日志。
--   判据与 bus/poll 的惰性加载(12-fix-8)一致: 没加载过 => 一定没在跑。
local ok, ctrl = pcall(require, "bus/ctrl")
ctrl = mod("485 ctrl", ok, ctrl, nil)
local gpio = util.try("gpio")
if gpio then
    pcall(gpio.setup, config.MBUS_DE_PIN, 0)
    pcall(gpio.set, config.MBUS_DE_PIN, 0)
end
if ctrl then
    local sysc = cfgstore and cfgstore.load_sys()
    local boot = sysc and sysc.boot_mode or "idle"
    if boot == "sniff" then
        -- 开机直进嗅探: 这时才把 mon 拉进来(manual/platform 不走这条路)
        local okm, monmod = pcall(require, "bus/mon")
        mod("485 mon", okm, monmod, nil)
    end
    if boot == "manual" or boot == "platform" or boot == "sniff" then
        local ok, msg = ctrl.switch_mode(boot, true)
        log.info("boot", "  mode=" .. boot .. " -> " .. tostring(msg))
    else
        local ok, msg = ctrl.switch_mode("idle", true)
        log.debug("ctrl", "idle(boot): preserving config")
    end
end

-- stage 5: MQTT (预载于 stage 4, 这里只是确认)
local ok, iot = pcall(require, "iot/iot")
iot = mod("iot", ok, iot, "stage4 已预载", true)
if iot then
    pcall(iot.init)
    local sn = _G.get_device_sn and _G.get_device_sn()
    if sn and #tostring(sn) > 0 then
        pcall(iot.start)
    else
        log.warn("main", "  未烧 SN, MQTT 不建连")
    end
end
if snc and type(snc.start_warn_monitor) == "function" then
    pcall(snc.start_warn_monitor, 600)
end

-- stage 6: 前端指令层(按需加载) + 产线通道
-- ⚠️ 2026-12-04: 命令层不再开机常驻。svc/cmd 编译进堆要 69KB, 而 Lua 池
--   307KB 在 platform 档已经用掉 280KB —— 平台下发 60 点配置那一刻正是最
--   缺连续块的时候, 这 69KB 一压就必然 OOM(真机实测 W:APPLYTEST=60 直接
--   "not enough memory")。现场设备没人接控制台, 命令层本来一次都用不到;
--   改成本地第一条指令到达时才加载(见下面 _G.vcom_handle)。
--   📌 代价: 插上前端后第一次发指令会多几十毫秒(编译 cmd 那一坨), 之后一样。
local cmd_mod, cmd_tried = nil, false
local function load_cmd()
    if cmd_tried then return cmd_mod end
    cmd_tried = true
    local okm, m = pcall(require, "svc/cmd")
    cmd_mod = okm and m or nil
    if cmd_mod then
        pcall(cmd_mod.init)
        log.info("boot", "  cmd 按需加载完成 lua="
            .. tostring(math.floor(collectgarbage("count"))) .. "K")
    else
        log.error("boot", "  cmd 加载失败: " .. tostring(m))
    end
    return cmd_mod
end
-- 2026-12-09 真机实测(必须记住): platform 档和命令层抢内存
--   前端连上会先发 R:INFO 等 → svc/cmd 编译进堆 69KB(129K→189K);
--   之后再切 platform, 平台链路 mqtt.create 要 10.2KB 连续块时池里最大只剩 2KB,
--   日志是 "reconnect in N s: nil" 无限重试, 节点永远上不了平台。
--   → 进入 platform 那一刻把命令层整个卸掉(链路优先), 之后只走 svc/probe 子集。
--   切回 idle/manual 后 cmd_tried=false, 下一条指令到来时还能按需重载。
local function free_cmd(why)
    if not cmd_mod then return end
    cmd_mod = nil
    cmd_tried = false
    if _pkg_ok then package.loaded["svc/cmd"] = nil end
    collectgarbage("collect")
    collectgarbage("collect")
    log.info("boot", "cmd 层已让出(" .. tostring(why or "") .. ") lua="
        .. tostring(math.floor(collectgarbage("count"))) .. "K")
end
_G.vkbox_free_cmd = free_cmd
mod("cmd+prov", true, "lazy", "按需加载, 不占常驻", true)
local ok, prov = pcall(require, "sn/prov")
prov = mod("sn/prov", ok, prov, nil)
if prov then
    pcall(prov.init)
    sys.taskInit(function()
        local ok, ready = pcall(prov.wait_ready, 30000)
        if ok and ready then
            log.info("boot", "  vuart=COM" .. tostring(prov.uart_id()))
        else
            log.error("boot", "  VUART 30s 内未就绪")
        end
    end)
end

-- V2 日志优化：开机摘要 + 4G netlog + R:BOOT 快照
local function boot_report()
    if cfgstore then
        local poll = cfgstore.load_poll()
        local pull = cfgstore.load_pull()
        local infer = cfgstore.load_infer()
        log.info("boot", string.format("cfg  poll=%s(%d) pull=%s(%d) infer=%s(%d)",
            cfgstore.poll_src and cfgstore.poll_src() or "?", (poll and poll.regs and #poll.regs) or 0,
            cfgstore.pull_src and cfgstore.pull_src() or "?", (pull and pull.regs and #pull.regs) or 0,
            cfgstore.infer_src and cfgstore.infer_src() or "?", (infer and infer.regs and #infer.regs) or 0))
        if poll then
            log.info("boot", string.format("bus  uart1 %d %d%s%d de=%d slave=%d poll=%dms timeout=%dms",
                poll.baud or 9600, poll.databits or 8,
                ({[0]="N",[1]="E",[2]="O"})[poll.parity or 0] or "N", poll.stopbits or 1,
                config.MBUS_DE_PIN, poll.slave or 1, poll.interval_ms or 5000, poll.timeout_ms or 500))
        end
    end
    if mobile then
        local st = mobile.status() or -1
        log.info("boot", string.format("4G   iccid=%s sim=rdy(%.2fs) net=%s csq=%s",
            tostring(mobile.iccid() or "-"), os.clock() - _t0,
            ({[0]="未注册",[1]="已注册",[2]="搜网中",[3]="被拒绝",[5]="漫游"})[st] or "?",
            tostring(mobile.csq() or "-")))
    end
    if iot then
        local s = iot.status()
        log.info("boot", string.format("iot  want=%d conn=%d mode=%s manual=%d host=%s:%s",
            s.want_run and 1 or 0, s.connected and 1 or 0, s.mode or "?",
            s.manual_on and 1 or 0, tostring(s.host or "-"), tostring(s.port or "-")))
    end
end

-- 4G netlog: 变化驱动打点 (SIM 就绪/注网/驻网/掉网)
local ST_NAME = {[0]="未注册",[1]="已注册",[2]="搜网中",[3]="被拒绝",
                 [4]="未知",[5]="漫游已注册",[6]="仅 SMS",[7]="仅 SMS 漫游",[8]="仅紧急"}
local t0 = os.clock()
local last_st, last_csq = nil, nil

local function rssi_line(tag)
    local st = mobile.status() or -1
    local csq, rsrp, snr = mobile.csq(), mobile.rsrp(), mobile.snr()
    local s = string.format("%-9s [%5.2fs] status=%d(%s) csq=%s rsrp=%s snr=%s",
        tag, os.clock() - t0, st, ST_NAME[st] or "?", tostring(csq),
        tostring(rsrp), tostring(snr))
    if st == 1 or st == 5 then
        local c = mobile.scell()
        if c then s = s .. string.format(" %s%s band=%s tac=%s eci=%s",
            tostring(c.mcc), tostring(c.mnc), tostring(c.band),
            tostring(c.tac), tostring(c.eci)) end
    end
    log.info("net", s)
end

sys.taskInit(function()
    -- SIM 就绪
    while not mobile.simPin() do sys.wait(500) end
    log.info("net", string.format("[%5.2fs] SIM ready iccid=%s imsi=%s num=%s",
        os.clock() - t0, tostring(mobile.iccid()), tostring(mobile.imsi()),
        tostring(mobile.number())))

    -- 状态变化驱动
    local reg_at = nil
    while true do
        local st = mobile.status() or -1
        local csq = mobile.csq()
        local chg = (st ~= last_st)
            or (type(csq)=="number" and type(last_csq)=="number"
                and math.abs(csq-last_csq) >= 2 and csq < 99)
        if chg then
            if st == 3 then
                log.warn("net", string.format("[%5.2fs] 注册被拒! 网络侧不允许本卡接入", os.clock()-t0))
                rssi_line("REG-DENY")
                log.warn("net", "  → 查机卡绑定/区域限制/欠费; iccid=" .. tostring(mobile.iccid()))
            elseif st == 1 or st == 5 then
                reg_at = reg_at or os.clock()
                rssi_line("REG-OK")
                log.info("net", string.format("[%5.2fs] 驻网成功 耗时 %.2fs ip=%s",
                    os.clock()-t0, os.clock()-reg_at,
                    tostring(socket.localIP() or "-")))
            else
                rssi_line("NET")
            end
            last_st, last_csq = st, csq
        end
        sys.wait(1000)
    end
end)

-- 控制台入口: 少数几条不依赖命令层的先就地应答, 其余按需加载 svc/cmd。
--   为什么 R:BOOT 要留在外面: 它读的是本文件里的 BOOT_LINES, 而它就是
--   "命令层还没加载时"最常被问的一条(前端连上先要开机快照)。
--   为什么 W:APPLYTEST 也在外面: 它要验的正是【没人接控制台时】平台下发
--   60 点放不放得下。走 cmd 就会先压 69KB 进来, 测出来必然偏悲观甚至假失败。
local function console_write(s)
    local okp, prov = pcall(require, "sn/prov")
    local id = (okp and prov and prov.uart_id) and prov.uart_id() or nil
    local u = util.try("uart")
    if id and u then pcall(u.write, id, s .. "\r\n") end
end

_G.vcom_handle = function(line)
    -- 命令层已经加载 → 全部交给它(它是完整实现, 给得更全)
    if cmd_mod then return cmd_mod.handle(line) end
    if line == "R:BOOT" then
        boot_report()
        return true
    end
    local n = line:match("^W:APPLYTEST=?(%d*)$")
    if n then
        local okp, lk = pcall(require, "iot/vkboxlite_link")
        local text
        if not okp or not lk or type(lk.self_test) ~= "function" then
            text = "RET:FAIL:APPLYTEST:no module"
        else
            local ok2, err = lk.self_test(tonumber(n) or 60)
            text = ok2 and ("RET:APPLYTEST=OK;" .. tostring(err))
                or ("RET:FAIL:APPLYTEST:" .. tostring(err))
        end
        console_write(text)
        return true
    end
    -- 轻量诊断/轻量读命令: 也不加载命令层 —— platform 档的池子就那么点,
    --   命令层一进来就量不出"还剩多少连续空间"了(那才是命门); 而且 60 点
    --   配置落盘之后命令层的【源码 42KB】根本进不来, 这几条要能顶上,
    --   否则设备会变成"控制台失联"(见 svc/probe.lua 文件头)。
    if line == "R:MEM" or line == "R:STAT" or line == "R:BIND" or line == "R:MODE"
        or line == "R:PULLCFG" or line == "W:PULLCFG"
        or line == "W:CLRPULL" or line:match("^W:RESERVE=")
        or line:match("^W:CFG=") then
        local okp, probe = pcall(require, "svc/probe")
        if okp and probe then
            local handled, text = probe.handle(line)
            if handled then
                console_write(text)
                return true
            end
        end
    end
    -- platform 档: 命令层一律不加载(内存留给 $vkbox/v1 链路, 见 free_cmd 注释)
    local okc, ctrl = pcall(require, "bus/ctrl")
    local cmode = (okc and ctrl and type(ctrl.get_mode) == "function") and ctrl.get_mode() or nil
    if cmode == "platform" or cmode == "pollpull" then
        local okp, probe = pcall(require, "svc/probe")
        if okp and probe then
            local handled, text = probe.handle(line)
            if handled then
                console_write(text)
                return true
            end
        end
        console_write("RET:FAIL:" .. (line:match("^%w+:[%w_]+") or "cmd")
            .. ":platform 档不加载命令层(内存留给平台链路), 需要完整指令请先 W:MODE=idle")
        return true
    end
    local c = load_cmd()
    if not c then
        -- ⚠️ 2026-12-07 真机: platform 档 60 点在跑时池子只剩 8~9KB 连续块, 命令层
        --   (源码 42KB)永远加载不进来 —— 于是"切回 idle 放开总线"/"看/设开机档"
        --   全部发不动, 设备看起来像锁死在那一个档里。这三条要用的 ctrl/cfg 本来
        --   就常驻, 所以命令层进不来时落回轻量层(语义与命令层同一份实现)。
        --   命令层能加载时【优先命令层】: 它的 W:MODE 还要作废 W:CSHARD 暂存会话,
        --   那套状态在 cmd 里, 轻量层碰不到。
        if line:match("^W:MODE=") or line:match("^W:BOOTMODE=") or line == "R:BOOTMODE" then
            local okp, probe = pcall(require, "svc/probe")
            if okp and probe then
                local handled, text = probe.handle(line)
                if handled then
                    console_write(text)
                    return true
                end
            end
        end
        return false
    end
    return c.handle(line)
end

log.info("boot", string.format("===== done %dms  lua=%d/%dK =====",
    math.floor((os.clock() - _t0) * 1000),
    math.floor(collectgarbage("count")),
    math.floor(collectgarbage("count") * 1024 / 300)))

sys.run()
