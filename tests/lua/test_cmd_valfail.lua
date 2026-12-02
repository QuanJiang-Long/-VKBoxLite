-- test_cmd_valfail.lua —— R:VAL 的应答契约 (2026-11-13 起, 2026-12-01 重写)
--
-- 历史:
--   11-12 现场: 缓存里有 60 行, json.encode 在池子见底时抛 not enough memory,
--     而 jencode 的兜底是回一坨 {} → RET:VAL={} 被前端读成"缓存空着"。
--     两件事(拼不出来 / 本来没数据)在应答里长一个样。
--   11-26: 改 each_by_addr + 逐行 encode + tx_stream。
--   12-01 真机: 60 点 manual 档只剩 ~19KB 余量, 每秒 60 次 C 层 encode +
--     512B table.concat 还是把池子顶死, 设备回
--       RET:FAIL:handler error:not enough memory for buffer allocation
--     (没有 "cmd.lua:行号" —— C 层 luaL_prepbuffsize 抛的, 说明死在
--      concat/encode 那一步), 前端一条实时值都看不到。
--
-- 现在的实现: 行 JSON 直接拼串 + 拼一行发一行, 完全不碰 json.encode,
--   也不做 table.concat。本文件钉住这些契约:
--   1) 60 行能一条不落地发出来, 而且【json.encode 坏了也照发】(不再依赖它)
--   2) 缓存确实是空的 → RET:VAL=[] (新设备/没轮询就是这个样子)
--   3) name/alias 里的引号、反斜杠、控制符按 JSON 规则转义(alias 可以是中文)
--   4) 非有限值(nan/inf) 回 null —— 不许把 "nan" 原样发出去把整条应答弄坏
--   5) 应答永远是一整行(中间不许有换行), 分多次写出去, 每次都不大
--   6) 第一行就拼不出来 → 一个字的 RET:VAL= 都不发, 回 RET:FAIL:VAL:<原因 池水位>
--   7) 发到一半才出错 → 补 \r\n 把半行收掉, 绝不冒充完整数据
--
-- 跑法: tools\run_lua_tests.bat test_cmd_valfail.lua

package.path = 'firmware/?.lua;firmware/?/init.lua;' .. package.path

local writes = {}
local ROWS = {}        -- collector 里的行(扁表: addr/value/ts/dtype/name)
local BOOM_AT = nil    -- 非 nil = 迭代到第 N 行时抛错
local BOOM_MSG = "迭代器炸了"
local USED = 293544

package.preload["util"] = function()
    local L = {}
    for _, lv in ipairs({ "debug", "info", "warn", "error" }) do L[lv] = function() end end
    local libs = {
        uart = { VUART_0 = 4,
                 write = function(_, s) writes[#writes + 1] = s return #s end,
                 read = function() return "" end, on = function() end },
        json = { encode = function()
            -- R:VAL 现在【不该】再走 json.encode。谁要是改回去, 这里立刻炸,
            --   用例 ① 就会红 —— 这就是本文件最想钉住的一条。
            error("R:VAL 不该再调 json.encode", 0)
        end, decode = function() return {} end },
        rtos = { meminfo = function(k)
            if k == "lua" then
                if USED < 0 then error("meminfo 不可用", 0) end
                return 307192, USED, 307192
            end
            return 198000, 76000, 90000
        end },
    }
    return { log = function() return L end,
             get = function(n) return libs[n] end,
             try = function(n) return libs[n] end }
end
package.preload["core/config"] = function() return { BAUD = 9600 } end
package.preload["sn/sn"] = function()
    return { state = function() return "empty" end, imei = function() return "" end,
             uid = function() return "" end, locked = function() return false end }
end
package.preload["bus/ctrl"] = function()
    return { get_mode = function() return "manual" end, status = function() return {} end }
end
package.preload["bus/mon"] = function() return { is_detecting = function() return false end } end
-- collector: 和真身同形状 —— each_by_addr() 返回闭包, 行数据不复制(给引用)
package.preload["data/collector"] = function()
    return {
        snapshot = function() return ROWS end,
        each_by_addr = function()
            local i = 0
            return function()
                i = i + 1
                if BOOM_AT and i == BOOM_AT then error(BOOM_MSG, 0) end
                local r = ROWS[i]
                if not r then return nil end
                return r.name or ("R" .. i), r
            end
        end,
        stats = function() return {} end,
    }
end
package.preload["iot/mqttcfg"] = function() return { load = function() return {} end } end
package.preload["cfg"] = function()
    return { load_poll = function() return { regs = {} } end,
             load_pull = function() return { regs = {} } end,
             poll_src = function() return "fskv" end,
             pull_src = function() return "fskv" end,
             load_sys = function() return { boot_mode = "idle" } end,
             load_infer = function() return { regs = {} } end,
             load_alias = function() return {} end }
end

_G.DEBUG = true
local cmd = require "svc/cmd"
cmd.init()

local failed, checked = 0, 0
local function check(name, ok, detail)
    checked = checked + 1
    if ok then
        print(string.format("ok   %s", name))
    else
        failed = failed + 1
        print(string.format("FAIL %s: %s", name, tostring(detail or "")))
    end
end

-- ask 返回 { text = 拼起来的整条, writes = 每次 uart.write 的段 }
local function ask(line)
    writes = {}
    cmd.handle(line)
    return { text = table.concat(writes, ""), writes = writes }
end

local function mkrows(n)
    local rows = {}
    for i = 1, n do
        rows[i] = { addr = 100 + i, value = i, dtype = "uint16",
                    name = "点" .. i, ts = 1700000000 + i }
    end
    return rows
end

-- ===== 1) 60 行: json.encode 已经坏了, 应答照样要出 =====
ROWS, BOOM_AT, USED = mkrows(60), nil, 293544
local r1 = ask("R:VAL")
local body1 = r1.text:sub(1, -3)
local n1 = 0
for _ in body1:gmatch('"addr":%d+') do n1 = n1 + 1 end
check("① 60 行一条不落(不再经过 json.encode)", n1 == 60, "数到 " .. n1)
check("① 开头结尾像一条数组",
    body1:sub(1, 9) == "RET:VAL=[" and body1:sub(-1) == "]",
    string.format("%q", body1:sub(1, 20)))
check("① 一整行(中间没有换行)", not body1:find("\n", 1, true), string.format("%q", body1))
check("① 字段名和前端读的一致(name/addr/value/ts/dtype)",
    body1:find('"name":"点1"', 1, true) and body1:find('"value":1', 1, true)
    and body1:find('"dtype":"uint16"', 1, true),
    string.format("%q", body1:sub(1, 120)))
check("① 确实是分多次写出去的", #r1.writes >= 60, #r1.writes)
check("① 每次写的段都不大(峰值 = 一行)",
    (function() for _, s in ipairs(r1.writes) do if #s > 256 then return false end end return true end)(),
    "有超过 256B 的段")

-- ===== 2) 缓存真的是空的: 不许报失败 =====
ROWS, BOOM_AT = {}, nil
local r2 = ask("R:VAL")
check("② 空缓存回 RET:VAL=[] (新设备本来就是这样)",
    r2.text == "RET:VAL=[]\r\n", string.format("%q", r2.text))

-- ===== 3) alias 里的引号/反斜杠/控制符要转义(alias 允许中文) =====
ROWS = { { addr = 1, value = 7, dtype = "uint16", name = 'a"b\\c\nd', ts = 1 } }
local r3 = ask("R:VAL")
check("③ 引号被转义", r3.text:find('"name":"a\\"b', 1, true) ~= nil, string.format("%q", r3.text))
check("③ 反斜杠被转义", r3.text:find('\\\\c', 1, true) ~= nil, string.format("%q", r3.text))
check("③ 换行被转义成 \\n(不许真的换行)",
    r3.text:find('\\nd', 1, true) ~= nil and not r3.text:sub(1, -3):find("\n", 1, true),
    string.format("%q", r3.text))

-- ===== 4) 非有限值: 回 null, 不许把 "nan"/"inf" 原样发出去 =====
ROWS = {
    { addr = 1, value = 0 / 0, dtype = "float32", name = "v1", ts = 1 },
    { addr = 2, value = math.huge, dtype = "float32", name = "v2", ts = 2 },
}
local r4 = ask("R:VAL")
local n4 = 0
for _ in r4.text:gmatch('"value":null') do n4 = n4 + 1 end
check("④ nan/inf 都回 null", n4 == 2, string.format("%q", r4.text))
check("④ 整条仍是合法形状(没有 nan/inf 这种 JSON 里不存在的写法)",
    r4.text:sub(1, 9) == "RET:VAL=[" and not r4.text:find('"value":nan', 1, true)
    and not r4.text:find('"value":inf', 1, true),
    string.format("%q", r4.text))

-- ===== 5) 第一行就炸: 一个字的 RET:VAL= 都不发, 回 FAIL + 池水位 =====
ROWS, BOOM_AT, BOOM_MSG, USED = mkrows(60), 1, "not enough memory for buffer allocation", 293544
local r5 = ask("R:VAL")
check("⑤ 改成 RET:FAIL:VAL:", r5.text:sub(1, 13) == "RET:FAIL:VAL:", string.format("%q", r5.text))
check("⑤ 带的是那句真原因", r5.text:find("not enough memory", 1, true) ~= nil, string.format("%q", r5.text))
check("⑤ 带池水位(分清【拼不出来】和【没有数据】)",
    r5.text:find("pool 293544/307192", 1, true) ~= nil, string.format("%q", r5.text))
check("⑤ 一个字的假 RET:VAL= 都没发", r5.text:find("RET:VAL=", 1, true) == nil, string.format("%q", r5.text))
check("⑤ 仍然是一整行", r5.text:sub(-2) == "\r\n" and not r5.text:sub(1, -3):find("\n", 1, true),
    string.format("%q", r5.text))

-- ===== 6) 发到一半才炸: 补 \r\n 收掉半行, 不许冒充完整数据 =====
ROWS, BOOM_AT, BOOM_MSG = mkrows(60), 4, "半路炸了"
local r6 = ask("R:VAL")
check("⑥ 半张表不会被当成完整数组(结尾不是 ])",
    r6.text:sub(-2) == "\r\n" and r6.text:sub(1, 9) == "RET:VAL=[" and r6.text:sub(-3) ~= "]\r\n",
    string.format("%q", r6.text:sub(-30)))
check("⑥ 已经发出去的行没被吞掉", r6.text:find('"addr":101', 1, true) ~= nil, string.format("%q", r6.text))
check("⑥ 仍然是一整行", not r6.text:sub(1, -3):find("\n", 1, true), string.format("%q", r6.text))

-- ===== 7) 没有 snapshot() 也能跑 (行数据不复制) =====
ROWS, BOOM_AT = mkrows(60), nil
package.loaded["data/collector"].snapshot = nil
local r7 = ask("R:VAL")
check("⑦ 只靠 each_by_addr 就能出应答(不再依赖 snapshot 的副本)",
    r7.text:sub(1, 9) == "RET:VAL=[" and #r7.text > 100, string.format("%q", r7.text:sub(1, 20)))

if failed > 0 then
    print(string.format("FAIL: %d 条不过 (%d 条)", failed, checked))
    os.exit(1)
end
print("PASS: R:VAL —— 拼一行发一行; 不再碰 json.encode/table.concat; 拼不出来就直说, 空缓存才叫没有数据")
