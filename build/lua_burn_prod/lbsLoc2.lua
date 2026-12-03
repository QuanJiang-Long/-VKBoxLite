-- 生产档占位模块（真正的 lbsLoc2.lua 没有烧进这份固件）
--
-- 为什么需要它：iot.lua 里有一句 pcall(require, "lbsLoc2") 做"库缺失"诊断，
--   LuaTools 合并时会要求这个文件存在。
-- 行为：request 立即返回 nil → iot 的 locationWay 恒为 0（不定位），
--   其余字段照常上报。对 60 点采集没有任何影响。
local M = { version = function() return "disabled(prod)" end }

function M.request(_timeout) return nil, nil end

function M.getLocation(cb)
    if type(cb) == "function" then pcall(cb, nil, nil) end
    return nil
end

return M
