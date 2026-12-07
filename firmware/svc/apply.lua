--[[
svc/apply.lua - 配置提交：归一化 -> 落盘 -> 重启轮询 -> 平台回报

为什么单独成模块(2026-12-04)：
  平台下发 60 点那一刻，设备内存刚好在最紧的地方。原来这条路的调用方
  (iot 的 on_apply)是 `pcall(require, "svc/cmd")` 再取 commit_config ——
  也就是【在最缺内存的一秒，现拉一个 69KB 的命令层进来】。真机实测
  (platform 档)池用 280K/307K、最大连续块 6~8K，而 11KB 的 config.apply
  报文 + 12KB 点表 + 5KB JSON 已经要 28K 连续，再多 69KB 必然 OOM。

  所以把"提交"这一条路(连同它的 trc 采样)搬出来：
    - cmd.lua 仍然 require 它(W:CFG / W:CFINISH 走同一条路，绝不另写一份)
    - iot 的 on_apply 直接 require "svc/apply"，不再惊动整个命令层
  这样落盘时只多一个 ~6KB 的小模块，而不是 69KB。

接口：
  M.commit(t)            提交一份【已解码】的配置表 -> (true) 或 (false, 原因)
  M.pollmod(load)        bus/poll 惰性加载(原样搬来，W:RAW/STAT 还要问)
  M.poll_loaded()
  M.lua_free()           Lua 池剩余字节(nil = 拿不到)
  M.trc_on(bool)         打开分阶段采样(只在开发版的 reg_debug_cmds 里调)
  M.trc_begin(nbytes) / M.trc_sample(stage) / M.trc_freed() / M.trc_regs(n)
  M.trc_pick()           -> (最近一条, 上一条) 给 R:CTRACE 用
  M.trc_line(tr, tag)
]]

local util = require "util"
local log = util.log()
local rtos = util.try("rtos")
local fskv = util.try("fskv")
local cfgstore = require "cfg"
local ctrl = require "bus/ctrl"
-- iot 只用来"落盘后让平台侧回一次配置版本"(reply_config)。
-- 取不到就跳过，不能因为取不到而让落盘失败。
local iot = util.try("iot/iot")

local M = {}

local SLOT_POLL, SLOT_PULL = "poll", "pull"

-- ============================================================
-- 保存后软重启(2026-12-07, 用户定的方向)
-- ============================================================
-- 为什么: 这台设备的 Lua 池分配器【不合并相邻空闲块】, 跑一段时间就碎成
--   "总量还剩二十几 KB, 连 1184B 连续块都拿不到"。落盘之后要做的下一件事
--   (平台再推一次 / 重造 node.register 报文) 全都要连续大块, 于是真机上
--   反复出现"落盘成功, 下一步就 E/mem / VM exit"。
--   保存后软重启一次 = 每次保存完池子都是干净的, 上面那些"落盘前腾内存"的
--   补丁退化成双保险。
--
-- ⚠️ 三个必须先做的事(顺序不能乱):
--   1) 回执/应答先发出去 —— 平台那条回执在 RAM 里(S.pending_result), 重启
--      就没了; PC 那条 RET:CFG=OK 也得先写完串口。调用方负责等, 这里只管重启。
--   2) fskv 再 save 一次 —— shards_save 提交后清残段只 fskv.set(k,""), 没 flush,
--      不补这一下重启就白清了(fskv 大值块没腾出来)。
--   3) boot_mode 对齐到当前模式 —— ⚠️ 2026-12-07 用户定的口径: 跟随【只在
--      保存配置这一刻】发生(切档 W:MODE 不写 boot_mode, "运行 A、开机 B" 照旧
--      可用)。因为保存后要软重启, 重启完必须还落在现在这个档, 所以这时才把
--      boot_mode 对齐到当前模式 —— 没保存配置就完全按老逻辑走, 一个字节都不动。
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

-- Lua 池剩余字节(拿不到回 nil —— 单测/纯 5.1 里没有 rtos)。
local function lua_free()
    if not rtos then return nil end
    local ok, total, used = pcall(rtos.meminfo, "lua")
    if ok and type(total) == "number" and type(used) == "number" then
        return total - used
    end
    return nil
end
M.lua_free = lua_free

-- ⚠️ 12-fix-8 (2026-10-28): bus/poll 改成【惰性 require】(见 bus/ctrl.lua 的说明)。
--   sniff 档不跑轮询, 这 14KB 常驻堆纯属白占; 而 sniff 档恰恰是现场崩的档位
--   (Lua 堆 307192 字节, 池用满 98.6% -> VM exit 重启)。
--   只有真的要碰轮询的命令(W:CFG / W:RAWTEST / R:REG)才会把它拉进来。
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

-- ==== 分阶段内存采样 (只在开发版) ====
-- 两个数缺一不可:
--   used = 即时水位。相邻两次一减 = 这一步【留在堆上】多少。
--   max  = rtos.meminfo("lua") 的 max_used, 【自开机以来】的峰值。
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
    -- 只保最近两条: 现场往往是"保存失败 -> 再发 R:CTRACE", 失败那条最值钱,
    -- 不能被下一次点保存挤掉
    if TR then TR_LAST = TR end
    TR = { arg = nbytes, regs = -1, tot = -1, s = {} }
    if rtos then
        local ok, t = pcall(rtos.meminfo, "lua")
        if ok and type(t) == "number" then TR.tot = t end
    end
    trc_sample("enter")
end
M.trc_begin = trc_begin

-- 归一化之后调, 顺手做一次 full GC 再采样。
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

-- 一条采样 ≈ 200B, 单独 concat 一份字符串、单独一行发出去。
local function trc_line(tr, tag)
    if not tr then return nil end
    local p = { string.format("%s arg=%d regs=%d tot=%d", tag, tr.arg, tr.regs, tr.tot) }
    for i = 1, #tr.s do p[#p + 1] = tr.s[i] end
    return table.concat(p, " | ")
end
M.trc_line = trc_line

-- R:CTRACE 用: (最新一条, 上一条)
function M.trc_pick()
    return TR, TR_LAST
end

-- 提交一份【已解码】的配置表: 归一化 -> 落盘 -> 按需重启轮询 -> 平台回报。
-- W:CFG(整行一次到)、W:CFINISH(分片攒齐)、平台 config.apply 共用这一条。
--   ⚠️ 为什么必须共用: 分片上传存在的唯一理由是"一整行 4KB 在轮询中接不进
--   来", 它只改【传输怎么分片】, 不改存储格式也不改校验。要是 CFINISH 自己
--   再写一遍提交逻辑, 两条路迟早某个校验或某次落盘行为分叉 —— 那种 bug 只会
--   以"手动保存能成、分片保存 somehow 不能成"的形式在现场撞见。
-- 返回 (true) 或 (false, 原因)。原因一律由调用方原样带进 RET:FAIL:CFG:
function M.commit(t)
    -- 第二个参数 true = 在 t 上【原地】归一化, 不再新建第二张表。
    --   11-12 现场 56 点这一段 +13048B, 那就是"归一化的第二份" —— 解码表
    --   和归一化表同时在堆上, 一次保存的入场费因此是 decoded+norm ≈ 28KB。
    -- ⚠️ 这里敢原地, 是因为 t 是调用方现解的私有表, 不进任何缓存;
    --    缓存里那份(raw)必须走纯函数路径, 见 cfg.lua 12-fix-3 的约定
    local n, err = cfgstore.normalize_poll(t, true)
    -- inplace 之后 n == t, 所以这一段应当贴着 0(还在涨就说明没走到原地路径)
    trc_sample("norm")
    -- ⚠️ 归一化失败就地返回: 采样的"停在第几段"就是"死在第几步",
    --    这里再多走一段 freed, 读的人会以为归一化过了
    if not n then return false, tostring(err) end
    trc_regs(n)
    trc_freed()
    local cur_mode = ctrl.get_mode()
    local slot = (cur_mode == "platform") and SLOT_PULL or SLOT_POLL
    local ok, serr
    -- 落归一化后的 n, 不再用 save_poll(t): 后者会在内部再 normalize 一遍,
    --   等于把 128 个寄存器表(~30KB)白造第二次
    -- ⚠️ 外面套 pcall 只为【诊断】: 保存路径万一 raise(真机只回一句
    --   "not enough memory", 看不到栈), 把 cfgstore.stage 带进应答里,
    --   现场就能看出死在哪一步("@shard.seg7" = 第 7 段写盘)。
    local saver = (slot == SLOT_PULL) and cfgstore.save_pull_norm or cfgstore.save_poll_norm
    local pok, a1, a2 = pcall(saver, n)
    if pok then
        ok, serr = a1, a2
    else
        ok, serr = false, "保存路径异常@" .. tostring(cfgstore.stage or "?") .. ": " .. tostring(a1)
    end
    -- 落盘内部那份 jencode 字符串已经还掉了, used 看不见它; 靠 max 的涨幅
    trc_sample("saved")
    if not ok then return false, tostring(serr or "写入失败") end
    -- ⚠️ 2026-12-04: 落盘完立刻放掉【配置解码缓存】(cfg.lua 那份)。
    --   它装的是整份配置的解码表 + 各分片的原始 JSON, 60 行十几 KB ——
    --   而它缓存的正是刚落盘的那份(下次要读再从 fskv 解一遍就行)。
    --   真机实测: 60 点配置落盘后池子的常驻涨 25KB(其中就有这份缓存),
    --   最大连续块从 14336 掉到 10240 —— 平台再推一次 11KB 的报文就进不来了。
    --   这份是纯缓存, 放掉不影响任何东西(fskv 里的内容一个字没动)。
    --   ⚠️ 这里【不】额外 collectgarbage: 提交路径上一律不多做 GC(发布版的
    --   停顿预算, 见 tests/lua/test_cmd_ctrace.lua 那条断言)。缓存里的引用
    --   一去掉, 下一次自然 GC 就把这块还回池子 ✔。
    if cfgstore.drop_cache then pcall(cfgstore.drop_cache) end
    -- 34-fix: 进入 polling 档 (manual/platform) 时, 如果 poll 因为空配置
    --   没起来 (34-fix 的副作用, 之前一定起来), 现在写完要把 poll 启起来,
    --   否则用户添了表保存后什么都看不到
    -- idle/sniff 档: poll 本来就不该起, 即便 get_mode() 算出 SLOT_POLL
    --   也不在这两档起 (前端不会在这两档发配置, 这层防御是兜底)
    local in_poll_mode = cur_mode == "manual" or cur_mode == "platform"
    -- 配置提交就是在配轮询, 这里该把 poll 拉进来
    local poll = pollmod(true)
    if not poll then return false, "bus/poll 不可用" end
    if poll.needs_restart(n) then
        if poll.is_running() then
            poll.stop()
            poll.apply_cfg(n)
            -- ⚠️ 必须带槽: poll.start() 不传 src 会把 curSlot 强制置成 "poll"
            -- 第二个参数 = 刚归一化好的那份, start 里就不再 reload_cfg 了
            poll.start(slot, n)
        else
            poll.apply_cfg(n)
            if in_poll_mode then poll.start(slot, n) end
        end
    else
        poll.apply_cfg(n)
        if in_poll_mode and not poll.is_running() then
            -- 34-fix: needs_restart 不成立但 poll 没起来 (例如:
            --   manual 档进入时空 ds_poll → 34-fix 不起 → 用户添
            --   寄存器表但 baud/slave 没动 → needs_restart=false →
            --   之前没人调 poll.start). 补起
            poll.start(slot, n)
        end
    end
    if iot and iot.reply_config then pcall(iot.reply_config) end
    -- 重启轮询(建块计划)之后采一次。还是 +15KB 往上跳就说明没走到传 n 的那条路
    trc_sample("done")
    -- ⚠️ 2026-12-07(用户定的方向): 保存后软重启一次。这里只【置位】——
    --   真重启必须等调用方把回执/应答发出去(平台回执在 RAM, PC 应答要写完
    --   串口), 见文件头那三条。手动档由 cmd 延迟 1.5s 重启, 平台档由链路层
    --   等 pending_result 发完再重启。
    want_reboot = true
    return true
end

return M
