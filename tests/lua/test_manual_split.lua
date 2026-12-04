-- test_manual_split.lua —— 手动档拆到 iot/manual.lua 之后的结构单测
--
-- 背景 (2026-12-03, 真机 Air780EP):
--   platform 档常驻 lua 296280/307192, 池里最大连续块只剩 3KB ->
--   mqtt.create 那次 ~15KB 的大申请失败 -> "E/mem memory allocation failed"
--   -> Lua VM 退出 -> 切 platform 档设备直接重启。
--   根因之一: 手动档那套代码跟 platform 档挤在同一个 iot.lua 里,
--   platform 档白背着它(约 25KB)。拆开之后 platform 档不背了。
--
-- 这个测试盯的是"结构": 谁该在哪、谁不该在哪、共享表是不是同一张。
-- 跑法: tools\run_lua_tests.bat test_manual_split.lua

local fails = 0
local function ok(c, what)
    if not c then
        print("FAIL: " .. what)
        fails = fails + 1
    end
end

local function read(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

-- 源码路径: 仓库里是 firmware/..., 仿真器里(工作目录=staging) 是 lua/...
local function read_src(rel)
    local s = read("firmware/" .. rel)
    if not s then s = read("lua/" .. rel) end
    return s
end

local iotSrc = read_src("iot/iot.lua")
local manualSrc = read_src("iot/manual.lua")
ok(iotSrc ~= nil, "读得到 firmware/iot/iot.lua")
ok(manualSrc ~= nil, "读得到 firmware/iot/manual.lua")
if not iotSrc or not manualSrc then os.exit(1) end

-- ===== 1. 手动档的实现必须在 manual.lua 里 =====
for _, fn in ipairs({
    "local function build_items", "local function publish", "local function try_connect",
    "local function on_mqtt", "local function send_meta", "local function send_gw_res",
    "local function send_hello", "local function build_subs", "local function refresh_subs",
}) do
    ok(manualSrc:find(fn, 1, true) ~= nil, "manual.lua 里有 " .. fn)
    ok(iotSrc:find(fn, 1, true) == nil, "iot.lua 里已经没有 " .. fn)
end

-- ===== 2. platform 档的实现必须留在 iot.lua, 且不在 manual.lua =====
for _, fn in ipairs({
    "local function platform_publish", "local function platform_on_apply",
    "local function platform_tick", "local function lane_loop",
}) do
    ok(iotSrc:find(fn, 1, true) ~= nil, "iot.lua 里有 " .. fn)
    ok(manualSrc:find(fn, 1, true) == nil, "manual.lua 里没有 " .. fn)
end
ok(manualSrc:find('require "iot/vkboxlite', 1, true) == nil
    and manualSrc:find('get_link(', 1, true) == nil,
    "manual.lua 不碰新协议的链路层(只是注释里提到)")

-- ===== 3. 惰性加载: manual.lua 只能在 get_manual() 里被 require =====
local gi = iotSrc:find("local function get_manual()", 1, true)
ok(gi ~= nil, "iot.lua 里有 get_manual()")
if gi then
    local body = iotSrc:sub(gi, gi + 900)
    ok(body:find('"iot/manual"', 1, true) ~= nil, "get_manual() 里 require iot/manual")
    -- 顶层不能直接 require(否则 platform 档一开机就背上了)
    local topReq = iotSrc:find('"iot/manual"', 1, true)
    ok(topReq == nil or topReq > gi, "iot.lua 顶层没有 require iot/manual(必须惰性)")
end

-- ===== 4. 共享表: S 必须是同一张(两边改都看得见) =====
local iot = require "iot/iot"
ok(type(iot._shared) == "table", "iot._shared 是表")
if type(iot._shared) == "table" then
    ok(type(iot._shared.S) == "table", "_shared.S 是表")
    for _, k in ipairs({ "get_mode", "lane", "active_cfg", "alias_map", "heap_info" }) do
        ok(type(iot._shared[k]) == "function", "_shared." .. k .. " 是函数")
    end
    -- reset_state 不能换表: 换表之后 manual.lua 抓住的引用就失效了
    local rs = iotSrc:find("local function reset_state()", 1, true)
    ok(rs ~= nil, "iot.lua 里有 reset_state()")
    if rs then
        local body = iotSrc:sub(rs, rs + 4000)
        local nextFn = body:find("\nlocal function", 2, true)
        if nextFn then body = body:sub(1, nextFn) end
        -- 注释里提到 "S = {" 不算(那只是说明为什么不能这么写)
        local codeOnly = {}
        for ln in (body .. "\n"):gmatch("([^\n]*)\n") do
            if ln:match("^%s*%-%-") == nil then codeOnly[#codeOnly + 1] = ln end
        end
        local code = table.concat(codeOnly, "\n")
        ok(code:find("S = {", 1, true) == nil, "reset_state 里没有 `S = {`(换表会让 manual.lua 的引用失效)")
        ok(code:find("local fresh = {", 1, true) ~= nil, "reset_state 用 `local fresh = {` + 就地回填")
    end
    ok(iotSrc:find("for k in pairs(S) do S[k] = nil end", 1, true) ~= nil,
        "reset_state 就地清空 S(保住 manual.lua 抓住的引用)")
end

-- ===== 5. manual.lua 能加载, 且导出齐全 =====
local okm, manual = pcall(require, "iot/manual")
ok(okm, "iot/manual 能加载: " .. tostring(manual))
if okm then
    for _, fn in ipairs({ "publish", "task_main", "kick", "hold", "hello", "is_connected", "build_subs" }) do
        ok(type(manual[fn]) == "function", "manual." .. fn .. " 是函数")
    end
end

if fails > 0 then
    print(string.format("FAIL: %d 个断言不过", fails))
    os.exit(1)
end
print("PASS: 手动档拆到 iot/manual.lua —— 结构/惰性加载/共享表/导出")
