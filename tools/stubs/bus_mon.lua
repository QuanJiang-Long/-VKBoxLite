-- 生产档占位模块（真正的 bus/mon.lua 没有烧进这份固件）
--
-- 为什么需要它：LuaTools 的「合并」步骤会静态解析 require "bus/mon"，
--   脚本列表里找不到 mon.lua 就直接报「合并失败: 缺少 mon.lua 请添加」。
--   这个空壳让合并通过，同时不带 24KB 的嗅探代码。
--
-- 什么时候会被加载：只有用户主动切 sniff 档、或打开嗅探页（R:INFER 等）
--   才会 require 到它。manual/platform/idle 档全程不加载，堆上零成本。
-- 行为：所有能力一律"不可用"，start 返回 false → ctrl 会回 "FAIL sniff start"。
local M = {}

local EMPTY = {
    running = false, detecting = false, detected = nil, gen = 0,
    baud = 9600, frames = 0, rsps = 0, reqs = 0, pending = 0,
    last_rx = 0, buf = 0, rx_bytes = 0, errs = 0, alloc_err = 0,
    orphans = 0, paired = 0,
}

function M.is_running() return false end
function M.is_detecting() return false end
function M.start() return false, "此固件不含嗅探(生产档未烧 bus/mon.lua)" end
function M.stop() end
function M.status() return EMPTY end
function M.infer() return { regs = {} } end
function M.infer_page() return { regs = {}, total = 0 } end
function M.infer_view() return { regs = {}, total = 0 } end
function M.recent_frames() return {} end
function M.detect_result() return nil end
function M.request_detect() return false end
function M.restart_detect() return false end
function M.load_infer() return false end
function M.pick_dtype() return nil end
function M.set_infer_view() end
function M.set_infer_watch() end
function M.start_auto_save() end
function M.stop_auto_save() end
function M.update_row_name() end
function M.trim_reqs() end

M.disabled = true
return M
