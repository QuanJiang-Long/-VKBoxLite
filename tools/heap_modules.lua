-- heap_modules.lua —— 量每个模块的字节码成本(仿真器里跑)
-- 用法: 仿真器工程里 LUA_TEST=heap_modules.lua
local MODS = {
    "util", "util/mqtt_util", "core/config", "data/collector", "bus/mbus",
    "iot/pubsched", "iot/mqttcfg", "iot/vkboxlite", "iot/vkboxlite_link",
    "bus/mon", "bus/poll", "bus/ctrl", "iot/iot", "svc/cmd", "svc/guard",
    "sn/sn", "sn/prov", "cfg",
}

local function read_file(path)
    local f = io.open(path, "rb")
    if f then local s = f:read("*a"); f:close(); return s end
    return nil
end

local function compile_file(path)
    local src = read_file(path)
    if src then
        local loader = loadstring or load
        local chunk, err = loader(src, "@" .. path)
        src = nil
        if chunk then return chunk end
        return nil, err
    end
    return loadfile(path)
end

local root = "build/lua_burn"
if not read_file(root .. "/iot/iot.lua") then root = "lua" end
print("== root = " .. root)
local keep, base = {}, nil
for _, m in ipairs(MODS) do
    collectgarbage("collect"); collectgarbage("collect")
    local b0 = collectgarbage("count")
    local path = root .. "/" .. m:gsub("%.", "/") .. ".lua"
    local chunk, err = compile_file(path)
    if chunk then
        keep[#keep + 1] = chunk
        collectgarbage("collect"); collectgarbage("collect")
        local b1 = collectgarbage("count")
        print(string.format("%-22s %7.1f KB", m, b1 - b0))
    else
        print(string.format("%-22s   (读不出来: %s)", m, tostring(err)))
    end
end
print("(数值是 64 位仿真器口径, 真机 32 位约为一半)")
