local util = require "util"
local log = util.log()
local sys = util.try("sys")

-- ⚠️ 2026-11-19: bus/mon 改成惰性 require(理由同下面的 bus/poll, 见 12-fix-8)。
--   嗅探模块 23.3KB 源码, 实测加载进 Lua 堆约 23KB; manual/platform 档一次都不
--   会碰它, 顶层 require 等于让这两个档白背 23KB(60 点配置当场就存不进)。
--   判据与 poll 完全相同: 【没加载过 => 一定没在跑/没在识别】。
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

-- 没加载 mon 时给前端看的空壳(字段名跟 mon.status() 一致, 前端不用改)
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

-- ⚠️ 12-fix-8 (2026-10-28): bus/poll 改成【惰性 require】。
--   sniff 档不跑轮询, 这个模块(21.6KB 源码 / 约 14KB 常驻堆)纯属白占。
--   现场实测: Lua 堆 307192 字节, idle 基线就 186KB(绝大部分是代码),
--   池用满 98.6% 时连协程栈都分配不出来 -> VM exit 重启。
--   判据: poll 没被加载 => 它一定没在跑(只有 ctrl/cmd 会起它, 而起它
--   之前必然先加载)。所以"问在不在跑"不需要把模块拉进来。
--   poll_tried=false 表示"从没问过要加载", 这时才允许免加载查询;
--   一旦加载过(哪怕失败), 后面都按已加载处理, 避免反复 require。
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

-- 没加载 poll 时给前端看的空壳(字段名跟 poll.status() 一致, 前端不用改)
local EMPTY_POLL = { running = false, timeout_ms = 500, baud = 9600, slave = 1,
                     interval = 5000, timeout = 0, regs = 0, gen = 0, zero = 0,
                     ok = 0, rounds = 0, werr = 0 }
local EMPTY_WRITE = { done = 0, queued = 0, fail = 0, qmax = 8 }

-- 34-fix: 当前模式. 之前 get_mode() 全靠 poll.is_running() / mon.is_running() 推导
--   (manual=轮询在跑+poll 槽 / platform=轮询在跑+pull 槽 / sniff=mon 在跑 /
--   idle=都没在跑). 34-fix 改了 poll: 槽空时不起轮询, "槽空=platform 档但
--   poll 没起" 这种状态下 get_mode 会误报 idle. 显式记一下最稳.
-- 启动默认 idle (没经过 switch_mode 时), 开机 boot 路径会立刻覆盖
local S = { cur = "idle" }

local SWITCH_DELAY_MS = 50
-- 运行模式 -> poll 配置槽(manual=手配 / platform=平台拉取)。MQTT 手动档跟着反着走:
-- 手动配置用手动档, 拉取配置必须用自动档(hello 应答走 config/get, 手动档不订)
-- "poll"/"pollpull" 是历史别名 (老 fskv 软切可能返回), 用 alias 处理
-- ⚠️ 2026-12-07 真机: 下面 switch_mode 里用的是 `slot == SLOT_PULL`, 而
--   SLOT_PULL 在本文件【从来没定义过】(它只是 svc/apply.lua / svc/cmd.lua
--   里的 local) —— 读的是 nil 全局, 那个比较恒为 false, 于是 platform 档
--   开机也一直去读【手动槽 ds_poll】。真机表现: ds_pull 里 60 点落得好好的,
--   has_pull_cfg() 也说有, 轮询却 `started(pull), regs=0`(ds_poll 是空的);
--   两槽都有配置时更糟 —— platform 档会去采手动档的点。
--   这里把两个常量真正定义出来, SLOT 表也用它们, 少一处字面量。
local SLOT_POLL, SLOT_PULL = "poll", "pull"
local SLOT = { manual = SLOT_POLL, platform = SLOT_PULL }
-- 记录 3: 删 MODE_ALIAS (历史别名映射)。项目测试阶段, 无老 fskv 兼容需求,
-- 老命令 W:MODE=poll/pollpull 现在直接被 normalize_sys 报 bad boot_mode。
-- SLOT 表保留: 内部映射 manual→"poll" 槽 / platform→"pull" 槽, 是 cfgstore API。

local function switch_delay()
    if not sys then return end
    local ok = pcall(sys.wait, SWITCH_DELAY_MS)
    if ok then return end
    pcall(sys.taskInit, function()
        pcall(sys.wait, SWITCH_DELAY_MS)
    end)
end

-- 离开 sniff 统一入口: 先停监听 + 抹掉名字, 再异步保存推断表 (A 方案, 2026-10)
--   2026-11: 退出 sniff 时先持久化, 下次进来可直接加载跳过识别
--   2026-11: 保存改为异步(后台协程), 避免阻塞 W:MODE 应答导致前端超时
--   名字只对当前这一轮有效: 退出 sniff 就抹干净, 下次进来是干净的表
--   (clear_alias 空表不写 fskv, 所以"进 sniff 兜底再清一次"不费 flash)
local function stop_sniff()
    local mon = monmod(false)       -- 没加载过 = 没在嗅探, 不为此把 23KB 拉进来
    if not (mon and mon.is_running()) then return end
    -- 2026-11: 先收集推断表数据(同步, 在 mon.stop 前)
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
    -- 2026-11: 停止自动保存定时器 + 停监听(同步)
    if mon.stop_auto_save then mon.stop_auto_save() end
    mon.stop()
    if cfgstore and cfgstore.clear_alias then pcall(cfgstore.clear_alias) end
    -- 后台写 flash: 不阻塞 W:MODE 应答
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
    -- 25-fix: from_boot 默认 false, 开机自启路径 (main.lua 的 boot_mode) 传 true
    --   跳过 platform 的 MQTT 连接前置检查 —— 开机时 iot.start 还没跑, MQTT
    --   还没连, 但 boot 路径应该正常进入, 连上后自动拉取
    from_boot = from_boot or false
    -- mon 没加载过 = 没在嗅探/没在识别: 下面几处"问一句"都走这条不加载的路
    local mon = monmod(false)
    if type(mode) ~= "string" then
        return false, "FAIL unknown mode (use manual/platform/sniff/idle)"
    end
    mode = mode:lower():gsub("^%s+", ""):gsub("%s+$", "")
    -- 记录 3: 软切删了。poll/pollpull 现在直接被 switch_mode 下游 (ctrl.status /
    -- poll.start 等) 拒掉, 不需要再翻译。简单些。
    -- 识别期间串口正被反复 uart.setup, 切模式会和它抢串口, 扫出来的结果不可信。
    -- 只放行 idle/stop —— 那是用户主动放弃识别的唯一逃生口
    if (mode == "manual" or mode == "platform" or mode == "sniff") and mon and mon.is_detecting() then
        return false, "BUSY: 正在识别通讯参数, 完成后自动开始旁听(或先 W:MODE=idle 放弃)"
    end
    if mode == "manual" or mode == "platform" then
        -- 33-fix: 撤掉 25-fix 的 platform MQTT 拦截. 让用户自由进 platform 档.
        --   之前 25-fix 要求 MQTT 已连接才能切, 体验不好 (用户想先进去看
        --   看但被弹窗打断). 现在改为: 不管 MQTT 连没连都让进.
        --   - 如果 ds_pull 有旧配置: poll.start("pull") 用旧配置起轮询
        --   - 如果 ds_pull 是空的: poll.start("pull") 也起, 但 for 循环空跑
        --     (空配置), 此时不触发现有活动. 看门狗停滞是误报, 后续再讨论
        --   - iot.pull_start() 会 kick MQTT 重连, 连上后自动拉新配置,
        --     拉到了 auto_apply 调 poll.start("pull") 重启轮询
        --   - 即使 host/port 没配, 也让用户进来 (前端的 pMqttHint 黄条会提示)
        -- 开机路径 (from_boot=true) 本来就没这个检查, 不受影响
        if mon and mon.is_running() then
            stop_sniff()
            switch_delay()
        end
        -- ⚠️ 2026-12-03: 别在这里就把 bus/poll 拉进来(pollmod(true) = 17KB 常驻堆)。
        --   platform 档的槽(ds_pull)在平台下发配置之前是空的 —— 那时候根本不需要
        --   轮询引擎, 却先把 17KB 背在身上, 于是:
        --     池里最大连续块从 6K 掉到 3K -> mqtt.create 那次大分配申请不到 ->
        --     "E/mem memory allocation failed" -> VM 退出 -> 设备重启。
        --   (真机实测: 切 platform 档就重启, 而同样内存下切 manual 档没事)
        --   现在: 先用 pollmod(false) 问"加载过没有"(没加载就没有可停的),
        --   真的要起轮询了(下面 have_cfg 为真)才加载 —— 那时正好是配置刚落盘、
        --   池子刚被腾过的时候。
        local pm = pollmod(false)
        if pm and pm.is_running() then pm.stop() end
        -- ⚠️ 2026-12-08 真机(必须做, 不然两套 60 点表直接崩):
        --   platform 档(ds_pull 60 点) 切 manual 档(ds_poll 60 点) 时, 拉取档那份
        --   归一化缓存(60 行 ≈ 24KB) 还挂在 cfg 的缓存里, dataCache 里的 60 行
        --   也还在 —— 池子只剩 8KB, manual 的 mqtt.create(10KB) 直接
        --   "E/mem memory allocation failed", 轮询协程连崩两次 -> hardfault 重启。
        --   同一时刻只可能采一张表: 换档先把两份缓存全放掉, 新档自己会从 fskv
        --   重新读(load_pull/load_poll 就在下面几行), 不额外多读一次 flash。
        if cfgstore and cfgstore.drop_cache then pcall(cfgstore.drop_cache) end
        do
            local okc, col = pcall(require, "data/collector")
            if okc and col and col.clear_all then pcall(col.clear_all) end
        end
        collectgarbage("collect")
        -- 档位先切再起轮询: iot.set_manual 会断开重连换订阅清单, 必须在
        -- 拉取握手之前就位, 否则 hello 发出去没人应答(platform 才需要)。
        -- ⚠️ 别把这里写反: set_manual(true)=手动档(订用户 topic),
        --    manual 用 ds_poll 槽所以要 true, platform 用 ds_pull 槽要 false。
        --    写反的后果是 manual 收不到自己的 topic、platform 订不上平台 topic,
        --    两个模式一起废
        local slot = SLOT[mode]
        -- ⚠️ 2026-12: 第二个参数 mode 是给 iot 的【档位意图】。
        --   只传 bool 不够: sniff 档也调 set_manual(false), 设备侧分不清
        --   "要去平台" 还是 "只是把手动订阅清掉"。
        if iot then pcall(iot.set_manual, mode == "manual", mode) end
        -- 34-fix: 模式对应的槽空着, 就不起轮询. 不起的好处:
        --   1) for 循环不会空跑 (空 regs 没活可干, 浪费串口/CPU)
        --   2) 看门狗不再被 "poll 起来了但 regs=0" 误判为"停滞"
        --   3) 用户界面更清晰: 看不到假的"轮询中"状态
        -- 起来后补路径:
        --   - manual: 用户在表单添寄存器表后 W:CFG 会重启 poll (见 cmd.lua W:CFG)
        --   - platform: iot.pull_start 拉到平台配置后 auto_apply 会启动 poll
        --             (见 iot.lua auto_apply)
        local have_cfg, why = true, nil
        if mode == "manual" then
            have_cfg, why = cfgstore and cfgstore.has_poll_cfg and cfgstore.has_poll_cfg()
        elseif mode == "platform" then
            -- ⚠️ 2026-12-04: platform 档【提前加载 bus/poll 模块】(只加载, 不起轮询)。
            --   为什么又要提前加载(2026-12-03 那次说的是"别提前加载", 前提变了):
            --     那时命令层常驻, 池子只剩 3K 连续块, mqtt.create 直接申请失败。
            --     现在命令层改成按需加载(svc/cmd 不再开机常驻), 池子空得多。
            --   真正的原因是【落盘那一刻】: 平台下发的 60 点报文 11KB, 落盘那
            --     一秒里池子里已经没有空间再编译一个 17KB 的模块(poll+mbus 的
            --     源码串 + 字节码要连续 30KB+), 实测连 10.3KB 的报文都申请不到
            --     ("E/mem ... alloc 10308")。开机时池子干净, 这时候加载只是把
            --     峰值从"落盘那一刻"挪到"开机那一刻" —— 源码串加载完就还掉,
            --     变成一块可复用的连续空间, 常驻并没有多占多少。
            if not pm then pm = pollmod(true) end
            have_cfg, why = cfgstore and cfgstore.has_pull_cfg and cfgstore.has_pull_cfg()
        end
        if have_cfg then
            -- 2026-11: 先加载配置到 poll 运行时, 再启动 (否则 R:REG 返回空)
            -- ⚠️ 11-24 真机 60 点: 这段原来会归一化出【两整份新表】——
            --   这里一次, start() 里 reload_cfg 又一次, 每份 60 行 ≈ 12KB。
            --   池子只剩 ~13KB 时第一份刚放下, 第二份就把 uart.setup 那 1KB
            --   接收缓冲挤掉, ensure_uart 里的 uart.setup 直接 raise →
            --   W:MODE=manual 回 "FAIL poll start"(现场看像"轮询起不来")。
            --   现在: 就地归一化(load_* 回来的本来就是归一化产物, 原地做幂等)
            --   + 把结果直接交给 start(start 拿到 c 就不再 reload_cfg), 全程零副本。
            local cfg = (slot == SLOT_PULL) and cfgstore.load_pull() or cfgstore.load_poll()
            local n = nil
            -- ⚠️ 2026-12-03: 到这一步才加载 bus/poll(17KB)。见上面 pollmod(false)
            --   那段的理由: platform 档空槽时背这 17KB 会把最大连续块压到 3K,
            --   mqtt.create 直接申请失败 -> 设备重启。
            if not pm then pm = pollmod(true) end
            if cfg and pm then n = cfgstore.normalize_poll(cfg, true) end
            -- pm 为 nil = bus/poll 加载失败(模块缺失), 当成起不来
            -- (n 可能为 nil: 归一化不过, start 里会退回 reload_cfg 自己再来一次)
            -- ⚠️ 起轮询前收一轮垃圾: 上一档留下的表/计划/串都是死的, 池子没合并
            --   之前 max 连续块抬不起来 —— 60 点现场切 manual 时 uart.setup 要
            --   1KB 连续块, 这一轮往往就是它能给出来的那一块。
            collectgarbage("collect")
            local sok, serr = false, nil
            if pm then sok, serr = pm.start(slot, n) end
            if not sok then
                -- 把真原因带出去: 11-24 现场只看到 "FAIL poll start", 实际是
                --   ensure_uart 里 uart.setup 抛了(内存), 为此白查了一轮。
                return false, "FAIL poll start" .. (serr and (": " .. tostring(serr)) or "")
            end
        else
            -- ⚠️ "没配过"和"读不出来"是两句话。11-12 现场这句 log 骗掉了
            --   一整轮排障: used 304K 时 flash 里那 56 行一个字没少, 只是
            --   那一次 load 抛了内存异常, 原因被丢成"空槽"。
            --   why 由 cfg.lua 的 load_* 出来时已经过 brief()(单行、≤80 字节)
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
            -- 进拉取档一律向平台报到(hello)并重新拉一次, 不再看 ds_pull
            -- 拉没拉过。之前只在 pull_src()=="default" 时才拉: 拿过一次
            -- 配置后再进 platform 就静默用旧配置, 平台那头看不到设备重新
            -- 上线, 而现场寄存器表可能已经在平台上改过了。拉取期间轮询继续
            -- 跑旧配置, 新配置到了由 auto_apply 立即生效
            local ok, err = iot and iot.pull_start()
            if not ok then
                -- 33-fix: 撤掉 25-fix 的 poll.stop() 回滚. 让用户进 platform 档,
                --   拉取失败时 poll 仍用 ds_pull 跑 (空/旧), 前端黄条会提示
                --   MQTT 未连接. MQTT 连上后 waitPullDone / auto_apply 会自动重拉
                log.warn("ctrl", "platform entered but pull_start failed: " .. tostring(err))
                S.cur = "platform"  -- 34-fix: 即便 pull_start 失败, 档位也切了
                return true, "OK platform (拉取未启动: " .. tostring(err) .. ")"
            end
            S.cur = "platform"  -- 34-fix: 记下当前 mode
            return true, "OK platform, pulling"
        end
        -- 手动档也向平台报到(hello)。平台侧不预知这台设备的具体配置, 靠
        -- 上报 auto-provision 补建 —— hello 是让平台知道"这台网关上线了"
        -- 的入口, 不发的话平台那头看不到设备。失败不回滚切模式: 手动档的
        -- 主职是采用户配的寄存器表, 平台那头看不到不影响采集。真没发出去
        -- 时 task_main 连上后会补发(见 iot.lua 的 hello on connect 分支)
        if iot then pcall(iot.hello) end
        S.cur = "manual"  -- 34-fix: 记下当前 mode
        return true, "OK manual started"

    elseif mode == "sniff" then
        -- 进 sniff 才真正加载 bus/mon(23KB): 从这一行往下 mon 一定非空
        mon = monmod(true)
        if not mon then return false, "FAIL bus/mon 加载失败" end
        -- sniff 档不跑轮询: poll 没加载过就说明它没在跑, 别为"问一句"
        -- 把 14KB 常驻堆拉进来(12-fix-8)
        local pm2 = pollmod(false)
        if pm2 and pm2.is_running() then
            pm2.stop()
            switch_delay()
        end
        if mon.is_running() then stop_sniff() end
        -- 2026-11: sniff 持久化 - 检查 ds_infer 是否有数据
        --   有 → 加载通讯参数, 跳过识别, 直接收帧
        --   无 → 走现有 auto_detect 流程
        -- ⚠️ 第二个返回值不能扔: "读不出来"(内存不足)和"没存过"都会走识别,
        --   但只有前者值得留痕 —— 不然用户看到的是"推断表又空了", 实际是
        --   那一次读取根本没成功。(以前写成 `a and b and b()` 一行, 原因
        --   在 and 链上被截掉了, 正是 11-12 那两个假话的同一个模式)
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
        -- A 方案 (2026-10): 进 sniff = 新一轮。正常路径上"退出已清", 这里
        --   这次是兜底(设备断电重启后开机直进 sniff, 走的是 start 不是
        --   stop, 上次的名字还留在 fskv)。clear_alias 空表不写 fskv, 不费 flash
        -- ⚠️ 2026-11: ds_infer 持久化后, 别名表待废弃, 但暂时保留兼容
        if cfgstore and cfgstore.clear_alias then pcall(cfgstore.clear_alias) end
        -- ⚠️ sniff 也要复位 manual_on (2026-10 修): 之前只有 manual/platform
        --   分支调 set_manual, 从 manual 切到 sniff 时 manual_on 仍是 true ——
        --   后果不止是上位机"当前档次"显示成"手动配置":
        --     ① 订阅清单错: build_subs 在 manual_on=true 时只订用户那条 sub,
        --        平台那 5 条(config/get + service/invoke ×2 + pset + pget)全不订
        --        → 平台在 sniff 档下发的东西设备一条都收不到
        --     ② 上报 topic 错: profile() 走用户 pub_topic, sniff 的数据/建档
        --        报给用户自己的 broker, 平台那头看不到设备
        --   set_manual(false) 会断开重连换订阅清单, 必须在识别起来之前做
        -- ⚠️ 2026-12: 传 mode="sniff" —— sniff 档【不连平台】(老协议已退役),
        --   设备侧不能把它当成"切去 platform"
        if iot then pcall(iot.set_manual, false, "sniff") end
        -- 2026-11: 有持久化参数时直接传给 mon.start, 跳过 auto_detect
        if mon.start(start_params) then
            -- 启动自动保存定时器 (B+C 策略) - 两种路径都要启动
            if mon.start_auto_save then mon.start_auto_save() end
            if start_params then
                -- 有持久化配置: 直接开始收帧, 不跑识别
                -- 2026-11: mon.start() 会清 _G.mon_detect_result, 这里要重新设置
                --   否则前端不显示"已识别：19200 / 8 数据位..."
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
                -- sniff 也向平台报到。失败不回滚: 旁听才是 sniff 的主职
                if iot then pcall(iot.pull_start) end
                -- 2026-11: 加载推断表到 mon 累加器 (让 build_topo 立即可用)
                if cfgstore and mon.load_infer then
                    pcall(mon.load_infer, c and c.regs or {}, c and c.slave or 1)
                end
                S.cur = "sniff"
                return true, "OK sniff started (from persist)"
            else
                -- 无持久化配置: 走现有识别流程
                mon.request_detect()
                if iot then pcall(iot.pull_start) end
                S.cur = "sniff"
                return true, "OK sniff started, detecting"
            end
        end
        return false, "FAIL sniff start"

    elseif mode == "idle" or mode == "stop" then
        -- ⚠️ 12-fix (2026-10-27): poll.stop() 不带 is_running() 守卫了 ——
        --   它现在无条件解绑 UART 回调 + 关串口。原来带守卫, 只跑过 mon
        --   没跑过 poll 时这个清理根本不执行, 切 idle 后 UART 还开着,
        --   总线上的字节照样被读走。
        --   12-fix-8: poll 从没加载过就不用停(它没绑过 UART), 也别为
        --   停它把 14KB 常驻堆拉进来。
        local pm3 = pollmod(false)
        if pm3 then
            pm3.stop()
            -- 2026-11-13: 停 poll 之后必须连采集缓存一起放开。
            --   ⚠️ 为什么单独加这一步: poll.stop() 只清它自己那份 regs
            --   (bus/poll.lua 的 M.stop), 缓存那侧只有 mon.stop() 会调
            --   collector.clear_all() —— 于是 manual -> idle 这条路【没人清】,
            --   那 60 行数据和它们的 id 字符串一直被 dataCache 攥着。
            --   现场证据: 冷开机空槽 used 270336, 存一次 60 行 + 轮询两分钟,
            --   切 idle 清完配置再 W:GC 两轮仍是 285320 —— 配置已经没了、
            --   GC 收了四轮, 还差这 ~15KB。
            --   这不会让 max 回来(同一个开机内 max 塌了不恢复, 11-13 实测),
            --   但它把"白占着的活引用"从曲线里摘掉, 下一步的量才好读。
            --   为什么挂在 pm3 非空这条路上: poll 从没加载过 = 没跑过轮询 =
            --   缓存必然是空的, 为清一个空缓存把 collector(10KB 源码)请进
            --   常驻堆是净亏 —— idle 开机那条路尤其亏。require 命中缓存,
            --   poll 在的时候它早就在了。
            local col = util.try("data/collector")
            if col then col.clear_all() end
        end
        stop_sniff()
        -- V2 日志优化：精简 idle 分支日志，from_boot 降 DEBUG
        local cleared, notcleared = {}, {}
        if not from_boot then
            cleared, notcleared = M.reset_user_cfg()
            log.info("ctrl", "idle: cleared " .. table.concat(cleared, "+"))
            -- 没清掉的槽必须说出口: 静默"清成功"会让下一次进 manual 拿到
            -- 用户以为已经删掉的旧表起轮询
            if #notcleared > 0 then
                log.warn("ctrl", "idle: NOT cleared " .. table.concat(notcleared, "+"))
            end
        else
            log.debug("ctrl", "idle(boot): preserving config")
        end
        S.cur = "idle"
        -- 第三、四个返回值是给 W:MODE 拼应答的(见 cmd.lua 的 cleared: 那段),
        -- msg 本身保持原样, 别把清单塞进去 —— switch_mode 的返回值有别的调用方
        return true, "OK idle (bus released)", cleared, notcleared

    else
        return false, "FAIL unknown mode (use manual/platform/sniff/idle)"
    end
end

-- 切回 idle 时的配置复位。清 485 三槽 + 手动档 MQTT, 首页配好的平台连接不动。
-- 返回真正清掉的项名, 由 switch_mode 拼进应答, 用户看得见"到底清了什么"。
--
-- ⚠️ 只走 idle/stop 分支, 因为只有那时 poll/mon 已经停了。poll/pollpull
--    正在用这两份配置, 清了等于当场自残。
-- ⚠️ manual_on 变了必须 kick 重连: 旧的 user/pass/topic 还挂在已建连的
--    client 上, 不 kick 的话设备会用旧凭证继续跑, 直到下次自然重连才生效
-- 返回 (cleared, failed): 清掉的槽名 + 想清但没清掉的槽名:原因。
-- failed 非空时前端必须显示, 否则"切 idle"报成功是在骗人
function M.reset_user_cfg()
    local cleared, failed = cfgstore.reset_user()
    -- wrote=false = 手动档本来就是干净的(从没配过), 不能报"已清空"骗用户
    local ok, err, wrote = mqttcfg.clear_manual()
    if ok then
        if wrote then cleared[#cleared + 1] = "mqtt_manual" end
    else
        -- 复位失败不能让切 idle 失败(总线已经放了, 回退会自相矛盾),
        -- 但必须留痕: 否则用户以为清干净了, 下次进 pollpull 拿旧配置起轮询
        log.warn("ctrl", "reset mqtt_manual fail:", tostring(err))
        failed[#failed + 1] = "mqtt_manual:" .. tostring(err)
    end
    -- 手动档开着时旧凭证还挂在已建连的 client 上, 必须重连换一套
    if wrote and iot then pcall(iot.kick) end
    return cleared, failed
end

-- 前端据此高亮对应的卡。platform 要单列一张卡, 不能和 manual 混:
-- 两者跑的是两套配置(手配 / 平台拉), 混在一起用户看不出当前在采哪份
-- 34-fix: 优先用 S.cur (switch_mode 记下的), 兜底用 poll/mon 推导
--   S.cur 必中; 兜底只在 S.cur 没更新过的极端路径才需要 (例如设备启动后
--   switch_mode 还没被调用过, 此时 S.cur="idle" 也是对的)
function M.get_mode()
    return S.cur
end

function M.is_busy()
    local pm = pollmod(false)
    local mm = monmod(false)
    return ((pm and pm.is_running()) or (mm and mm.is_running())) and true or false
end

-- 单元测试用: bus/poll 到底有没有被拉进来 (12-fix-8)。
-- 模拟器里 package.loaded 不存在, 没法从外面查, 所以自己报。
function M.poll_loaded()
    return poll_mod ~= nil
end

function M.status()
    local pm = pollmod(false)
    local mm = monmod(false)
    return {
        mode = M.get_mode(),
        busy = M.is_busy(),
        -- 前端区分"手动配置"和"拉取配置"两张卡用的就是这两个字段:
        -- poll_src = manual/pull 当前在采哪份; pull_ready = ds_pull 拉过没有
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
