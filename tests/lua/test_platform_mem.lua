-- test_platform_mem.lua --- 2026-12-09
-- Platform mode must give its memory to the $vkbox/v1 link, not to svc/cmd.
--
-- Real-device failure that motivated this (2026-12-09 10:09):
--   frontend connects -> sends R:INFO -> svc/cmd (69KB) is compiled into the heap
--   -> user switches to platform -> mqtt.create needs a 10.2KB contiguous block
--   but the largest free block is 2KB -> endless "reconnect in N s: nil",
--   the node never reaches the platform.
--
-- Guard rails:
--   * main.lua exports _G.vkbox_free_cmd and refuses to load svc/cmd in platform
--   * iot.pull_start calls it before starting the link
--   * svc/probe answers R:MODE / R:PULLCFG / W:PULLCFG (the frontend needs them
--     in platform mode where svc/cmd is unavailable)
--
-- Usage: tools\run_lua_tests.bat test_platform_mem.lua

local probe = require "svc/probe"

local failed, checked = 0, 0
local function ok(cond, what)
    checked = checked + 1
    if cond then
        print("ok   " .. what)
    else
        failed = failed + 1
        print("FAIL " .. what)
    end
end

local function read_file(p)
    local f = io.open(p, "rb")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

-- 1) probe must handle the commands the frontend polls in platform mode
local handled, text = probe.handle("R:MODE")
ok(handled == true, "R:MODE handled by probe")
ok(type(text) == "string" and text:find("RET:MODE=", 1, true) ~= nil,
    "R:MODE replies RET:MODE=")

handled, text = probe.handle("R:PULLCFG")
ok(handled == true, "R:PULLCFG handled by probe")
ok(type(text) == "string" and (text:find("RET:PULLCFG=", 1, true) ~= nil
    or text:find("RET:FAIL:PULLCFG", 1, true) ~= nil), "R:PULLCFG replies")

handled, text = probe.handle("W:PULLCFG")
ok(handled == true, "W:PULLCFG handled by probe")
ok(type(text) == "string" and (text:find("RET:PULLCFG", 1, true) ~= nil
    or text:find("RET:FAIL:PULLCFG", 1, true) ~= nil), "W:PULLCFG replies")

-- 2) main.lua: free_cmd + platform guard
local main_src = read_file("firmware/main.lua")
ok(main_src ~= nil, "can read firmware/main.lua")
ok(main_src and main_src:find("_G.vkbox_free_cmd", 1, true) ~= nil,
    "main.lua exports _G.vkbox_free_cmd")
ok(main_src and main_src:find('package.loaded["svc/cmd"] = nil', 1, true) ~= nil,
    "free_cmd really unloads package.loaded")
ok(main_src and main_src:find('ctrl.get_mode() == "platform"', 1, true) ~= nil,
    "main.lua refuses to load cmd in platform mode")
ok(main_src and main_src:find('R:PULLCFG', 1, true) ~= nil,
    "main.lua routes R:PULLCFG to the light layer")

-- 3) iot.pull_start frees the command layer before starting the link
local iot_src = read_file("firmware/iot/iot.lua")
ok(iot_src ~= nil, "can read firmware/iot/iot.lua")
ok(iot_src and iot_src:find("vkbox_free_cmd", 1, true) ~= nil,
    "iot.pull_start calls free_cmd")

if failed > 0 then
    print(string.format("FAIL: %d assertion(s) failed", failed))
    os.exit(1)
end
print(string.format("PASS: platform memory handoff (%d assertions)", checked))
