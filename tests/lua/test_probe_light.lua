-- test_probe_light.lua —— 轻量诊断层(svc/probe)的单测 (2026-12-04)
--
-- 为什么要有这个用例:
--   60 点配置一落盘, 池子的最大连续块掉到 10240, 而 svc/cmd 的源码 42KB
--   —— 那个状态下命令层【永远加载不进去】, 设备会变成"控制台失联"。
--   所以 R:MEM / R:STAT / R:BIND / W:CLRPULL 这几条走 svc/probe(不依赖命令层)。
--   这一层要是坏了, 现场就只剩"没应答"一种表现, 很难查。
--
-- 跑法: tools\run_lua_tests.bat test_probe_light.lua
local util = require "util"

-- util.try("rtos") 在纯 Lua 里拿不到 -> meminfo 那段自然跳过, 只验格式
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

-- 1) 未知命令不该被吃掉(留给命令层)
local handled, _ = probe.handle("R:SOMETHING_ELSE")
ok(handled == false, "未知命令不接(交给命令层)")

-- 2) R:MEM: 与 svc/cmd.lua 的 R:MEM 同格式
handled, text = probe.handle("R:MEM")
ok(handled == true, "R:MEM 认")
ok(type(text) == "string" and text:sub(1, 8) == "RET:MEM=", "R:MEM 应答前缀是 RET:MEM=")
ok(text:find("mode:", 1, true) ~= nil, "R:MEM 带 mode:")
ok(text:find("max:", 1, true) ~= nil, "R:MEM 带 max:")
ok(text:find("fail:", 1, true) ~= nil, "R:MEM 带 fail:")

-- 3) R:STAT: 与 svc/cmd.lua 的 R:STAT 同形(前端只读这四段)
--    注: mqtt 段来自 iot.status(), 而 iot 在纯 Lua 测试环境里未必起得来
--    (它要 mobile/uart 这些 C 库) —— 起不来就少这一段, 不算失败。
handled, text = probe.handle("R:STAT")
ok(handled == true, "R:STAT 认")
ok(type(text) == "string" and text:sub(1, 9) == "RET:STAT=", "R:STAT 应答前缀是 RET:STAT=")
ok(text:find('"mode"', 1, true) ~= nil, "R:STAT 带 mode 段")
ok(text:find('"guard"', 1, true) ~= nil, "R:STAT 带 guard 段")

-- 4) R:BIND: 平台绑定状态(link 起不来时给 FAIL, 也算有明确应答)
handled, text = probe.handle("R:BIND")
ok(handled == true, "R:BIND 认")
ok(type(text) == "string" and (text:find("RET:BIND=", 1, true) ~= nil
    or text:find("RET:FAIL:BIND", 1, true) ~= nil), "R:BIND 有明确应答")

-- 5) W:CLRPULL: 清平台槽
handled, text = probe.handle("W:CLRPULL")
ok(handled == true, "W:CLRPULL 认")
ok(type(text) == "string" and (text:find("RET:CLRPULL", 1, true) ~= nil
    or text:find("RET:FAIL:CLRPULL", 1, true) ~= nil), "W:CLRPULL 有明确应答")

-- 6) W:RESERVE=<n>
handled, text = probe.handle("W:RESERVE=0")
ok(handled == true, "W:RESERVE=0 认")
ok(type(text) == "string" and text:find("RET:RESERVE", 1, true) ~= nil, "W:RESERVE 有应答")

if failed > 0 then
    print(string.format("FAIL: %d 个断言不过", failed))
    os.exit(1)
end
print(string.format("PASS: 轻量诊断层 %d 个断言全过", checked))
