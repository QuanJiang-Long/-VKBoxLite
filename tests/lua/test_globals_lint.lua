-- test_globals_lint.lua —— 固件里【未定义全局】的静态检查 (2026-12-07)
--
-- 背景(真机): bus/ctrl.lua 的 switch_mode 里写了 `slot == SLOT_PULL`, 而
--   SLOT_PULL 在 ctrl 里从来没定义过(它只是 svc/apply.lua / svc/cmd.lua 里的
--   local) —— Lua 读未定义全局不报错, 拿到 nil, 那个比较恒为 false, 于是
--   platform 档开机一直去读【手动槽 ds_poll】。真机表现: ds_pull 里 60 点落得
--   好好的、has_pull_cfg() 也说有, 轮询却 `started(pull), regs=0`; 两槽都有
--   配置时更糟 —— platform 档会去采手动档的点。
--   这类 bug 编译期/运行期都不报错, 只能靠静态检查抓。
--
-- 做法: luac -p -l 把每个文件编译成字节码列表, 捞出所有 GETGLOBAL 的名字,
--   跟白名单(Lua 内建 + LuatOS 库 + 我们自己的两个全局)比。出现白名单之外的
--   名字 = 有个全局八成是没定义就用了。
--   ⚠️ 白名单刻意【紧】: 以后真要引入新的 LuatOS 库, 就在这里加一行 ——
--   那次"顺手"正好是复查它有没有被 require 进来的时候。
--
-- 跑法: lua tests/lua/test_globals_lint.lua   (需要 luac 在 PATH 上)

local ALLOW = {
  -- Lua 内建
  _G = 1, _ENV = 1, assert = 1, collectgarbage = 1, dofile = 1, error = 1,
  getmetatable = 1, ipairs = 1, load = 1, loadstring = 1, math = 1, next = 1,
  os = 1, pairs = 1, pcall = 1, print = 1, rawequal = 1, rawget = 1,
  rawset = 1, require = 1, select = 1, setmetatable = 1, string = 1,
  table = 1, tonumber = 1, tostring = 1, type = 1, unpack = 1, xpcall = 1,
  package = 1, coroutine = 1,
  -- LuatOS 库(用到才在这登记)
  bit = 1, json = 1, log = 1, mobile = 1, pack = 1, socket = 1, sys = 1,
  zbuff = 1,
  -- 我们自己的全局(main.lua 定义, 别的模块读)
  BUILD_ID = 1, VERSION = 1,
}

local fails = 0
local function fail(fmt, ...)
  print("FAIL: " .. string.format(fmt, ...))
  fails = fails + 1
end

-- 捞一个文件的 GETGLOBAL 名字。编译不过返回 nil, reason
local function globals_of(path)
  local p = io.popen('luac -p -l "' .. path .. '" 2>&1')
  if not p then return nil, "io.popen 不可用" end
  local out = p:read("*a")
  p:close()
  if out:find("unexpected symbol") or out:find("syntax error") or out:find("cannot read") then
    return nil, (out:gsub("\r?\n", " "):sub(1, 90))
  end
  local set, n = {}, 0
  -- luac -l 的行形如:  1\t[-]\tGETGLOBAL\t0 -1\t; pcall
  for name in out:gmatch("GETGLOBAL%s+[%-%d%s]+;%s*([%w_]+)") do
    if not set[name] then set[name] = true; n = n + 1 end
  end
  return set, n
end

-- ===== 0) 自检: 这条 lint 真的抓得到"没定义就用的全局" =====
--   不做这个自检, luac 不在 PATH / 正则写错都会让整条测试变成"永远绿"。
do
  local tmp = os.tmpname() .. ".lua"
  local f = io.open(tmp, "wb")
  f:write('local slot = "pull"\nif slot == SLOT_PULL then return 1 end\nreturn 0\n')
  f:close()
  local set = globals_of(tmp)
  os.remove(tmp)
  if not set then
    fail("自检没跑起来(luac 不可用?): %s", tostring(select(2, globals_of(tmp)) or "?"))
  elseif not set.SLOT_PULL then
    fail("自检失败: 造出来的未定义全局 SLOT_PULL 没被抓到, 这条 lint 是空的")
  end
end

-- ===== 1) 扫 firmware/ 下所有 .lua =====
local files = {}
do
  local p = io.popen('dir /b /s "firmware\\*.lua" 2>nul')
  if p then
    for line in p:lines() do
      line = line:gsub("\r", "")
      if line:match("%.lua$") then files[#files + 1] = line end
    end
    p:close()
  end
end
if #files == 0 then
  fail("没扫到任何 firmware/*.lua(在仓库根跑?)")
end

local skipped, checked = {}, 0
for _, path in ipairs(files) do
  local set, n = globals_of(path)
  if not set then
    skipped[#skipped + 1] = path .. "  (" .. tostring(n) .. ")"
  else
    checked = checked + 1
    local bad = {}
    for name in pairs(set) do
      if not ALLOW[name] then bad[#bad + 1] = name end
    end
    if #bad > 0 then
      table.sort(bad)
      fail("%s 用了白名单之外的全局: %s", path, table.concat(bad, ", "))
    end
  end
end

if #skipped > 0 then
  print("跳过(luac 5.1 语法解析不了, 多半是 5.3 语法):")
  for _, s in ipairs(skipped) do print("  " .. s) end
end

if fails > 0 then
  print(string.format("FAIL: %d 处", fails))
  os.exit(1)
end
print(string.format("PASS: 全局白名单检查 — %d 个文件, 未定义全局 0 处", checked))
