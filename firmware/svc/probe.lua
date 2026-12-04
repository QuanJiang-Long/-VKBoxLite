--[[
svc/probe.lua —— 轻量诊断: 不加载 svc/cmd 就能应答的几条

为什么单独一个模块(2026-12-04):
  svc/cmd 编译进堆要 42KB 源码(堆里约 19KB), 而 platform 档的池子本来就紧
  (307192 字节, 真机实测已用 26xKB)。现场随便发一条指令就把命令层拉进来,
  之后"还剩多少连续空间"这件事就没法量了 —— 而它恰恰是 platform 档的命门
  (60 点下发的 11KB 报文进不来)。所以这几条诊断走【不依赖命令层】的路。

命令:
  R:MEM          内存口径(与 svc/cmd.lua 的 R:MEM 同格式, 前端/工具都能认)
  W:RESERVE=<n>  占住/放掉一块【连续】空间(n=0 = 放掉)—— 见 link 的预留块

⚠️ R:MEM 的副作用(要知道再用): 试分配成功后立刻丢掉回收, 但那块空间会
  变成池里的一个空洞, 后面的大块申请可能就借着它成功了。所以 "查一次内存
  设备反而变好" 不是错觉 —— 现场别拿 R:MEM 的数字当"没动过"的基线。
]]

local util = require "util"
local log = util.log()
local rtos = util.try("rtos")

local M = {}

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

function M.handle(line)
    if line == "R:MEM" then return true, M.mem() end
    local n = line:match("^W:RESERVE=(%d*)$")
    if n then return true, M.reserve(tonumber(n) or 0) end
    return false, nil
end

return M
