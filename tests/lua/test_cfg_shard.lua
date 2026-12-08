-- test_cfg_shard.lua —— 寄存器表分片存储 (2026-11-12, 刀2)
--
-- 钉的是这一件事: 【任何一次分配的字节数都不许超过设备实测给得出的连续块】。
-- 现场实测(2026-11-12, boot_mode=manual, 56 行在跑):
--   lua:293064/307192  max:2048 fail:3072   —— 连续 3072B 都切不出来
-- 而老写法下这些动作每一个都要"一整块 = 整份配置的字节数":
--   读配置(fskv.get 回一整块 JSON) / 写配置(json.encode 出一整块) /
--   清配置(fskv.get 读 header 才能知道清没写过) —— 56 行那一整块实测 3791B。
-- 所以换介质(littlefs)无效: 探针在高水位连自己的 string.rep("x",8192) 都失败。
-- 唯一的出路是让每一次分配都待在一格里 —— 段宽 1024、段内最多 16 行。
--
-- 顺带钉 11-12 那两个假话再犯的机会:
--   1) "读不出来"必须和"没配过"分开报(见用例 6/8)
--   2) 提交前断电的分片配置【读不得】(用例 3) —— 拿半套寄存器表起轮询比
--      直接报错更坏: 用户看见设备在采一批他没配的地址
--
-- 本文件的 json 是一枚真编解码器(不是 test_cfg_kv 那种定长假 blob):
--   12-fix 那一轮的教训就是【替身不像, 测试全绿、现场全红】—— 老的
--   test_cmd_fs 把 io 当普通表来 fake, 于是字段查不到、测试照样过。
--   分片这段代码的正确性全在"编出来的字节怎么切、怎么拼回去", blob 长度
--   固定的假 json 一行都验不了。
-- 跑法: tools\run_lua_tests.bat test_cfg_shard.lua

package.path = 'firmware/?.lua;firmware/?/init.lua;' .. package.path

local FSKV_MAX = 4096   -- fskv 单值硬顶(C 层), 与 cfg.lua 的常量同值

local store = {}        -- fskv 的"flash": key -> 存进去的那串
local set_log = {}      -- 本次保存的写序, 用来验两阶段提交
local GETS = 0          -- fskv.get 被调了几次(验"存完读回不再重解")
local LIMIT = math.huge -- 模拟"当前还能切出多大的连续块"; 现场最坏 = 2048
local PEAK = 0          -- 本用例内成功分配过的最大尺寸(= 真机上的 alloc 请求)
local COMMIT_FAIL = false
local BIG_LIMIT = nil   -- 大值块预算(值 >=256B 的键数上限); nil = 不限

-- ===== 一次"分配": 超上限就抛, 和 C 层那句一模一样 =====
local function alloc(s)
  if #s > LIMIT then error('not enough memory for buffer allocation') end
  if #s > PEAK then PEAK = #s end
  return s
end

-- ===== 真 JSON(够覆盖配置里出现的类型: 表/数组/字符串/数字) =====
local ESC = { ['"'] = '\\"', ['\\'] = '\\\\', ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t' }
local function enc_str(s)
  return '"' .. (tostring(s):gsub('[%c"\\]', function(c)
    return ESC[c] or string.format('\\u%04x', c:byte())
  end)) .. '"'
end

local encode
local function is_array(v)
  local n = 0
  for _ in pairs(v) do n = n + 1 end
  if n == 0 then return true end -- 空表当数组(配置里的空 regs 就是这么来的)
  for k in pairs(v) do
    if type(k) ~= 'number' or k % 1 ~= 0 or k < 1 or k > n then return false end
  end
  return true
end

function encode(v)
  local t = type(v)
  if t == 'nil' then return 'null' end
  if t == 'boolean' then return tostring(v) end
  if t == 'number' then return tostring(v) end
  if t == 'string' then return enc_str(v) end
  if t ~= 'table' then error('encode: 不支持的类型 ' .. t) end
  local parts = {}
  if is_array(v) then
    for i = 1, #v do parts[i] = encode(v[i]) end
    return '[' .. table.concat(parts, ',') .. ']'
  end
  for k, val in pairs(v) do
    parts[#parts + 1] = enc_str(k) .. ':' .. encode(val)
  end
  table.sort(parts) -- 定序: 让"逐字节相同"这类断言写得出来
  return '{' .. table.concat(parts, ',') .. '}'
end

-- 递归下降解码。只认配置里会出现的语法, 但也【不认】错的语法(严格度对齐
-- 真 json: 解析失败必须 raise, cfg.lua 那边靠 pcall 兜)
local function decode(s)
  local i = 1
  local value -- forward decl
  local function ws()
    while i <= #s do
      local c = s:sub(i, i)
      if c == ' ' or c == '\t' or c == '\n' or c == '\r' then i = i + 1 else break end
    end
  end
  local function err(m) error('json decode: ' .. m .. ' @' .. i) end
  function value()
    ws()
    local c = s:sub(i, i)
    if c == '{' then
      local o = {}
      i = i + 1
      ws()
      if s:sub(i, i) == '}' then i = i + 1 return o end
      while true do
        ws()
        if s:sub(i, i) ~= '"' then err('expect key') end
        local k = value()
        ws()
        if s:sub(i, i) ~= ':' then err('expect colon') end
        i = i + 1
        o[k] = value()
        ws()
        local d = s:sub(i, i)
        i = i + 1
        if d == '}' then break end
        if d ~= ',' then err('expect comma or brace') end
      end
      return o
    end
    if c == '[' then
      local a = {}
      i = i + 1
      ws()
      if s:sub(i, i) == ']' then i = i + 1 return a end
      while true do
        a[#a + 1] = value()
        ws()
        local d = s:sub(i, i)
        i = i + 1
        if d == ']' then break end
        if d ~= ',' then err('expect comma or bracket') end
      end
      return a
    end
    if c == '"' then
      i = i + 1
      local buf = {}
      while true do
        local ch = s:sub(i, i)
        if ch == '' then err('unterminated string') end
        if ch == '\\' then
          local nx = s:sub(i + 1, i + 1)
          if nx == 'u' then
            buf[#buf + 1] = string.char(tonumber(s:sub(i + 2, i + 5), 16))
            i = i + 6
          else
            buf[#buf + 1] = ({ ['"'] = '"', ['\\'] = '\\', ['/'] = '/', n = '\n',
              r = '\r', t = '\t', b = '\b', f = '\f' })[nx] or nx
            i = i + 2
          end
        elseif ch == '"' then
          i = i + 1
          return table.concat(buf)
        else
          buf[#buf + 1] = ch
          i = i + 1
        end
      end
    end
    if c == 't' then
      if s:sub(i, i + 3) ~= 'true' then err('bad literal') end
      i = i + 4 return true
    end
    if c == 'f' then
      if s:sub(i, i + 4) ~= 'false' then err('bad literal') end
      i = i + 5 return false
    end
    if c == 'n' then
      if s:sub(i, i + 3) ~= 'null' then err('bad literal') end
      i = i + 4 return nil
    end
    local num = s:match('^%-?%d+%.?%d*[eE]?[%+%-]?%d*', i)
    if not num or num == '' then err('bad value, got ' .. tostring(c)) end
    i = i + #num
    return tonumber(num)
  end
  local v = value()
  return v
end

-- ===== fskv / json 替身 =====
package.preload['fskv'] = function()
  return {
    init = function() end,
    get = function(k)
      GETS = GETS + 1
      local v = store[k]
      if v == nil or v == '' then return nil end
      return alloc(v) -- C 层要把整块搬进 Lua 字符串: 尺寸不够就抛
    end,
    set = function(k, v)
      -- "提交失败"这一步 = 同一把键在本次保存里被写第二次(header 先 st=w、
      --   段写完后提交 st=r)。用 set_log 数, 别用 store 里有没有值: 上一个
      --   用例留下的值会把第一笔 header 写也拦掉, 那就测不到提交这一步
      if COMMIT_FAIL then
        for i = 1, #set_log do
          if set_log[i] == k then return false end
        end
      end
      set_log[#set_log + 1] = k
      if type(v) ~= 'string' then return false end
      if #v > FSKV_MAX then return false end -- 超限: 只返 false, 不抛
      if #v > LIMIT then error('not enough memory for buffer allocation') end
      -- 大值块预算: 值 >=256B 每个独占一个 4K block, 全片只有 14 个。
      --   BIG_LIMIT 打开时, 已占用的大值键数到了上限就拒写(返 false 不抛)
      --   —— 真机 2026-12-07 15:13:18 就是这个现象(`ds_pull.1 1557B false`)。
      if BIG_LIMIT and #v >= 256 then
        local used = 0
        for kk, vv in pairs(store) do
          if kk ~= k and type(vv) == 'string' and #vv >= 256 then used = used + 1 end
        end
        if used >= BIG_LIMIT then return false end
      end
      store[k] = v
      return true
    end,
    save = function() end,
    del = function(k) store[k] = nil end,
  }
end
package.preload['json'] = function()
  return {
    encode = function(v) return alloc(encode(v)) end, -- encode 的【产物】也要能装下
    decode = function(s) return decode(s) end,
  }
end

-- ===== "连续块"探针替身 =====
-- cfg.lua 写盘前真分配一次探连续块. 2026-11-21 起探针改成"≤1KB 用
--   string.sub(缓存串), >1KB 才用 string.rep"(rep 在 LuatOS 上会按 2 的幂
--   扩 buffer, 探 734B 实际要 3712B, 池子贴顶时自己把自己探死)。
--   所以这里两个都要能按 LIMIT 抛, 否则"写盘前预检"这条路测不到了。
--   默认关闭: 用例 6/8 要往 flash 里塞 3700B 的假老配置, 那不是固件分配。
local real_rep = string.rep
local real_sub = string.sub
local REP_ENFORCE = false
string.rep = function(s, n, ...)
  if REP_ENFORCE and type(n) == 'number' and n > LIMIT then
    error('not enough memory for buffer allocation')
  end
  return real_rep(s, n, ...)
end
string.sub = function(s, i, j, ...)
  if REP_ENFORCE and type(j) == 'number' and (j - (i or 1) + 1) > LIMIT then
    error('not enough memory for buffer allocation')
  end
  return real_sub(s, i, j, ...)
end

-- cfg.lua 里 json_cache/cfg_ver 是模块级状态, 换用例要拿一份干净的实例;
--   flash 也一起清空, 否则上一例的值会串进这一例(用例 5/6 自己要 seed 就在
--   fresh 之后写 store)
local function fresh()
  for k in pairs(store) do store[k] = nil end
  PEAK, LIMIT, COMMIT_FAIL = 0, math.huge, false
  BIG_LIMIT = nil
  set_log = {}
  GETS = 0
  return dofile('firmware/cfg.lua')
end

local fails = 0
local function eq(a, b, what)
  if a ~= b then
    print(string.format('FAIL: %s (期望 %s, 实际 %s)', what, tostring(b), tostring(a)))
    fails = fails + 1
  end
end
local function has(s, sub, what)
  if type(s) ~= 'string' or not s:find(sub, 1, true) then
    print(string.format('FAIL: %s (该含 %q, 实际 %q)', what, sub, tostring(s)))
    fails = fails + 1
  end
end
local function ok_(v, what)
  if v then print('FAIL: ' .. what .. ' (不该发生)') fails = fails + 1 end
end

-- 造 n 行寄存器。name 用满 16 字符, 让每行尺寸贴近现场(名字越短段越少,
--   拿短名字测出来的段数偏乐观)
local function rows(n, base)
  local r = {}
  for i = 1, n do
    r[i] = { addr = (base or 0) + i, count = 1, dtype = 'int32',
             name = 'Reg' .. i .. string.rep('x', 12 - #tostring(i)),
             alias = 'reg' .. ((base or 0) + i) }
  end
  return r
end

-- 数一下 flash 里实际【还写着】的键, 并回最大值。
--   空串 = 没写过(fskv 的语义, cfg.lua 通篇按这条判), 所以空串不算段
local function keys_of(k)
  local n, maxsz = 0, 0
  for key, v in pairs(store) do
    if v ~= '' and (key == k or key:sub(1, #k + 1) == k .. '.') then
      if #v > maxsz then maxsz = #v end
      if key ~= k then n = n + 1 end
    end
  end
  return n, maxsz
end

-- ===== 1) 56 行往返: 现场那个尺寸 =====
do
  local cfg = fresh()
  LIMIT = 2048 -- 现场最坏水位: 连续块只给得出 2048
  local ok, err = cfg.save_poll({ slave = 3, baud = 9600, interval_ms = 2000, regs = rows(56, 100) })
  eq(ok, true, '56 行在 max:2048 的水位上存得下: ' .. tostring(err))
  local seg, maxsz = keys_of('ds_poll')
  eq(type(seg) == 'number' and seg >= 3, true, '56 行确实切成多段(实得 ' .. seg .. ' 段)')
  if maxsz > 2048 then
    print(string.format('FAIL: 段尺寸顶破了设备给得出的块 (%d > 2048)', maxsz)); fails = fails + 1
  end
  if PEAK > 2048 then
    print(string.format('FAIL: 保存过程里申请过一块 %dB 的连续内存(> 2048)', PEAK)); fails = fails + 1
  end
  eq(store['ds_poll'] ~= nil, true, 'header 在')

  local c, why = cfg.load_poll()
  ok_(why, '56 行读回来不该带原因: ' .. tostring(why))
  eq(c and #c.regs or -1, 56, '读回来还是 56 行')
  eq(c and c.slave or -1, 3, '串口参数跟着 header 存住了')
  eq(c and c.interval_ms or -1, 2000, '轮询间隔存住了')
  eq(c and c.regs and c.regs[1] and c.regs[1].addr or -1, 101, '第 1 行是第 1 行')
  eq(c and c.regs and c.regs[56] and c.regs[56].addr or -1, 156, '第 56 行没串位')
  eq(c and c.regs and c.regs[56] and c.regs[56].name or '?', 'Reg56xxxxxxxxxx', '名字逐字节回来')
  if PEAK > 2048 then
    print(string.format('FAIL: 读取过程申请过 %dB 的块(> 2048)', PEAK)); fails = fails + 1
  end
end

-- ===== 2) 128 行(V2 的目标尺寸): 段数与峰值仍然都在一格里 =====
do
  local cfg = fresh()
  LIMIT = 2048
  local ok, err = cfg.save_poll({ slave = 1, regs = rows(128, 1) })
  eq(ok, true, '128 行存得下: ' .. tostring(err))
  local seg, maxsz = keys_of('ds_poll')
  if seg < 5 then
    print(string.format('FAIL: 128 行只切了 %d 段, 段宽闸门没生效', seg)); fails = fails + 1
  end
  if maxsz > 2048 or PEAK > 2048 then
    print(string.format('FAIL: 128 行的最大一次分配 %dB(段内最大 %dB), 顶破 2048', PEAK, maxsz))
    fails = fails + 1
  end
  local c, why = cfg.load_poll()
  ok_(why, '128 行读回来不该带原因')
  eq(c and #c.regs or -1, 128, '128 行原样读回')
end

-- ===== 3) 两阶段提交: "提交"失败的那一份【读不得】 =====
-- 断电停在 header(st=w) 与各段之间、或停在提交那一下, 结果都是 st 还是 w。
--   读侧必须拒绝, 并把原因交回去 —— 老写法会拿一份 regs 空着的 header 起轮询
do
  local cfg = fresh()
  COMMIT_FAIL = true -- 第二次写同一个键(= 提交)时 fskv 拒绝
  local ok, err = cfg.save_poll({ slave = 1, regs = rows(8, 1) })
  eq(ok, false, '提交失败必须判整次保存失败')
  has(err, '提交', '失败原因说清是提交这一步')

  -- 换一份干净的 cfg 实例(缓存归零), 模拟"设备重启后读到这份半成品"
  local cfg2 = dofile('firmware/cfg.lua')
  local c, why = cfg2.load_poll()
  has(why, '未提交', '半成品读不出来时, 原因是"分片未提交"')
  eq(type(c), 'table', '即便如此第一个返回值仍是表(设备要能起机)')
  eq(c == cfg2.default_poll, true, '回的是默认表, 不是那份半截配置')
  local hc, hwhy = cfg2.has_poll_cfg()
  eq(hc, false, '半成品不算"有配置可轮询"')
  has(hwhy, '未提交', 'has_poll_cfg 把原因传出去(不许读成"没配过")')
end

-- ===== 4) 缩表: 段数变少时旧残段必须清掉, 不能白占 fskv =====
do
  local cfg = fresh()
  cfg.save_poll({ slave = 1, regs = rows(56, 1) })
  local seg_before = keys_of('ds_poll')
  local ok = cfg.save_poll({ slave = 1, regs = rows(5, 1) })
  eq(ok, true, '缩表保存成功')
  local seg_after = keys_of('ds_poll')
  if seg_after >= seg_before then
    print(string.format('FAIL: 5 行只该 1 段, 段数没降(%d -> %d)', seg_before, seg_after)); fails = fails + 1
  end
  -- 残段: 序号比现在的 n 大的那些键, 内容必须是"没写过"(nil 或空串)
  local stale = 0
  for k, v in pairs(store) do
    local i = tonumber(k:match('^ds_poll%.(%d+)$'))
    if i and i > seg_after and v ~= '' then stale = stale + 1 end
  end
  eq(stale, 0, '多出来的残段清干净了')
  local c = cfg.load_poll()
  eq(c and #c.regs or -1, 5, '缩表后读回来是 5 行(残段没混进来)')
end

-- ===== 4b) 11-25: 冷读只留一份 (60 点"存得进、读不回"的最后一格) =====
--   分片段读回来的 raw 已经是紧凑行表, load_poll 就地归一化(inplace)并挂
--   norm_cache: 第二次 load 必须拿到【同一个表】。真机 60 点池子只剩 ~13KB,
--   两份(紧凑行 ≈10KB + 归一化新表 ≈12KB)并存时, 后面每条命令
--   (切 manual / R:CFG / uart.setup 那 1KB 接收缓冲)都差的就是这 10KB。
do
  local cfg = fresh()
  local ok, err = cfg.save_poll({ slave = 1, interval_ms = 5000, regs = rows(60, 1) })
  eq(ok, true, '60 行存得下: ' .. tostring(err))
  local c1, w1 = cfg.load_poll()
  ok_(w1, '60 行读回来不该带原因')
  eq(c1 and #c1.regs or -1, 60, '60 行读回行数')
  local c2 = cfg.load_poll()
  eq(c2, c1, '第二次 load_poll 复用同一份(只留一份常驻, 不再造第二张 60 行表)')
  eq(cfg.is_row(c1.regs[1]), true, '就地归一化后仍是紧凑行(行对象没有复制成哈希行)')
  eq(c1.regs[60].addr, 61, '就地归一化保留顺序/内容(rows(60,1) 的 addr 是 2..61)')
end

-- ===== 4c) 就地归一化失败时, raw 缓存必须丢掉(否则残表被当成配置) =====
do
  local cfg = fresh()
  store['ds_poll'] = encode({ slave = 1,
    regs = { { addr = 70000, count = 1, dtype = 'uint16', name = 'bad' } } })
  local c, why = cfg.load_poll()
  if why == nil then print('FAIL: 坏行却读成功了') fails = fails + 1 end
  eq(c == cfg.default_poll, true, '坏行回默认表')
  local ok = cfg.save_poll({ slave = 1, regs = rows(3, 1) })
  eq(ok, true, '坏行之后还能存好配置')
  local c2, w2 = cfg.load_poll()
  ok_(w2, '重存后读回不带原因')
  eq(c2 and #c2.regs or -1, 3, '重存后读回 3 行(失败那次的残表没留在缓存里)')
end

-- ===== 5) 老格式(整份 JSON 一个键)照样能读, 下一次保存自然迁成分片 =====
-- 迁移期最长一次保存, 所以不做双写兼容层: 这条钉的就是"读到就用"
do
  local cfg = fresh()
  store['ds_poll'] = encode({ slave = 7, interval_ms = 3000,
    regs = { { addr = 201, count = 1, dtype = 'uint16', name = 'Old1', alias = 'reg201' } } })
  local c, why = cfg.load_poll()
  ok_(why, '老格式读出来不该带原因')
  eq(c and c.slave or -1, 7, '老格式的参数读得出来')
  eq(c and #c.regs or -1, 1, '老格式的寄存器读得出来')
  cfg.save_poll({ slave = 7, regs = rows(20, 1) })
  local seg = keys_of('ds_poll')
  if seg < 1 then print('FAIL: 保存后没变成分片') fails = fails + 1 end
  local c2 = cfg.load_poll()
  eq(c2 and #c2.regs or -1, 20, '迁移后照样读得回')
end

-- ===== 6) 11-12 那个假话: 整块读不出来时, 不许说成"从没配过" =====
-- 老固件留下的就是这一大坨(实测 3791B); 池子只给得出 2048 时 fskv.get 抛的
--   是【异常】而不是 nil。以前的 kv_get 把两者都变成 nil, 于是
--   has_poll_cfg 回 false、log 打"poll 槽空, 暂不起轮询"、R:CFG 回默认表
do
  local cfg = fresh()
  store['ds_poll'] = '{' .. string.rep('a', 3700) .. '}' -- 一整块 3700B, 尺寸像就够
  LIMIT = 2048
  eq(cfg.poll_src(), 'read-fail', '整块读不出来时 src 不冒充 fskv/default')
  local hc, why = cfg.has_poll_cfg()
  eq(hc, false, '读不出来时不算有配置')
  has(why, '读不出来', 'has_poll_cfg 报的是"读不出来"')
  has(why, 'not enough memory', 'C 层那句跟着回来')
  local c, why2 = cfg.load_poll()
  eq(type(c), 'table', '仍然回一张表(开机路径不能拿到 nil)')
  has(why2, '读不出来', 'load_poll 同样如实报')
  -- 关键: 这次的失败【没被固化进缓存】。水位回到原样后同一条读要能成功
  local cfg2 = dofile('firmware/cfg.lua')
  store['ds_poll'] = encode({ slave = 4, regs = { { addr = 9, name = 'A', dtype = 'uint16' } } })
  local c2, w2 = cfg2.load_poll()
  ok_(w2, '换一份内容后重读不该带原因: ' .. tostring(w2))
  eq(c2 and c2.slave or -1, 4, '重读拿到的是 flash 里现在这份')
end

-- ===== 7) 清配置连段一起清, 清完是"真没写过"(不是"读不出来") =====
do
  local cfg = fresh()
  cfg.save_poll({ slave = 1, regs = rows(40, 1) })
  cfg.save_pull({ slave = 1, regs = rows(12, 1) })
  local cleared, failed = cfg.reset_user()
  eq(#(failed or {}), 0, '复位一个失败都没有: ' .. table.concat(failed or {}, ','))
  eq(cleared and #cleared or 0, 2, '两个 485 槽都报清掉了')
  for k in pairs(store) do
    if k:match('^ds_poll') or k:match('^ds_pull') then
      if store[k] ~= '' then
        print(string.format('FAIL: %s 还留着 %dB', k, #store[k])); fails = fails + 1
      end
    end
  end
  eq(cfg.poll_src(), 'default', '清完 src 认得出"没写过"')
  local hc, why = cfg.has_poll_cfg()
  eq(hc, false, '清完没有可轮询的配置')
  ok_(why, '清完是真没写过, 不许带"读不出来"这类原因: ' .. tostring(why))
end

-- ===== 8) 高水位下的清配置: 分片读得出, 老格式读不出但要说清真原因 =====
-- 这条就是 11-12 那次"切 idle 回了 RET:MODE=OK;cleared:mqtt_manual, 而 flash 里
--   那 56 行一个字没少"的两个分支: 修完之后, 分片该成功, 老格式该【失败且报原因】,
--   两种都不许静默报成功
do
  local cfg = fresh()
  cfg.save_poll({ slave = 1, regs = rows(56, 1) })
  LIMIT = 2048 -- header 只有一两百字节, 段根本不用读 —— 清得掉
  local cleared, failed = cfg.reset_user()
  eq(#cleared, 1, '分片配置在高水位下照样清掉')
  eq(#(failed or {}), 0, '不该有失败: ' .. table.concat(failed or {}, ','))
  eq(cfg.poll_src(), 'default', '真清干净了(不是假装清)')

  -- 换回老格式那一大坨: 这一步 fskv.get 就要 3791B, 给不出
  local cfg2 = dofile('firmware/cfg.lua')
  store['ds_poll'] = '{' .. string.rep('a', 3700) .. '}'
  LIMIT = 2048
  local cl2, fl2 = cfg2.reset_user()
  eq(#cl2, 0, '读不出来的老配置不许算"已清掉"')
  eq(#fl2, 1, '如实报回一个失败')
  has(fl2[1], 'manual', '失败清单里说清是哪个槽(用的是给用户看的友好名)')
  has(fl2[1], '读不出来', '原因是读不出来, 不是"没写过"')
end

-- ===== 9) 写序: header(st=w) 一定在各段之前, 提交头一定在最后 =====
do
  local cfg = fresh()
  cfg.save_poll({ slave = 1, regs = rows(24, 1) })
  local first, last = set_log[1], set_log[#set_log]
  eq(first, 'ds_poll', '第一笔写的是 header(先立 st=w)')
  eq(last, 'ds_poll', '最后一笔也是 header(提交 st=r)')
  eq(store['ds_poll']:find('"st":"r"', 1, true) ~= nil, true, '落盘的 header 是已提交状态')
  eq(store['ds_poll']:find('"st":"w"', 1, true), nil, '已提交的 header 里不该再有 st=w')
end

-- ===== 10) 写盘前预检: 最宽一段都装不下时, header 一个字节都不许动 =====
-- 2026-11-17 真机 60 点保存实测:
--   W:CBEGIN → RET:CBEGIN=OK max:4096 used:297056
--   W:CFINISH → RET:FAIL:CFG:分片5/5写入失败: fskv.set 拒写(值 961B):
--               not enough memory for buffer allocation
-- 写第 5 段才失败, header 早已被改成 st=w → 新配置不完整、旧配置读侧不认,
-- 设备等于没有可用配置。现在预检要在【写 header 之前】拦下来。
do
  local cfg = fresh()
  local ok = cfg.save_poll({ slave = 1, regs = rows(16, 1) })
  eq(ok, true, '先存一份好配置当"老配置": ' .. tostring(ok))
  local before = store['ds_poll']
  local c0 = cfg.load_poll()
  eq(c0 and #c0.regs or -1, 16, '老配置读得回 16 行')

  REP_ENFORCE = true
  LIMIT = 600           -- 连续块只剩 600B, 16 行最宽一段(≈1KB)必然装不下
  local ok2, err2 = cfg.save_poll({ slave = 1, regs = rows(20, 1) })
  REP_ENFORCE = false
  eq(ok2, false, '连续块不够时必须判保存失败')
  has(tostring(err2), '连续块', '失败原因说清是连续块不够: ' .. tostring(err2))
  eq(store['ds_poll'], before, 'header 一个字节都没动(老配置原样在 flash 里)')

  LIMIT = math.huge
  local c, why = dofile('firmware/cfg.lua').load_poll()
  ok_(why, '老配置还能读: ' .. tostring(why))
  eq(c and #c.regs or -1, 16, '读回来的还是原来那 16 行')
end

-- ===== 11) 存完读回: 不许再把整张表重解一遍 (2026-11-18, 60 点读不回) =====
-- 真机 60 点: 存完 used 300520/307192(只剩 6.7KB), R:CFG 直接
--   RET:FAIL:CFG:内存/内部异常: not enough memory。
--   根子是"写盘把缓存作废了", 紧接着的读要重读 fskv + 重解 + 再 normalize
--   一遍 —— 60 点就是连着两张 ~12KB 的表。
--   save_xxx_norm 落盘的那张就是随后交给 poll 跑的那张, 挂住它读回 0 分配。
do
  local cfg = fresh()
  LIMIT = 2048
  local n = cfg.normalize_poll({ slave = 2, baud = 9600, interval_ms = 3000, regs = rows(40, 1) })
  eq(cfg.save_poll_norm(n), true, '40 行(已归一化)存得下')

  GETS, PEAK = 0, 0
  local c = cfg.load_poll()
  eq(c == n, true, '读回的是刚提交的同一张表(不复制)')
  eq(GETS, 0, '读回没有再读 fskv(读一次 = 整块重解一遍)')
  eq(PEAK, 0, '读回 0 分配')
  eq(c and #c.regs or -1, 40, '内容还是 40 行')

  -- 缓存必须能被作废: 丢了之后回到 flash 重读, 内容一样
  cfg.drop_cache()
  local c2, w2 = cfg.load_poll()
  ok_(w2, '丢缓存后重读不带原因: ' .. tostring(w2))
  eq(c2 and #c2.regs or -1, 40, '丢缓存后重读仍是 40 行')
  eq(GETS > 0, true, '丢缓存后确实回到 fskv 读了')

  -- 写失败时不许拿 RAM 里的旧表顶: flash 那边已经是 st=w 的半成品
  --   (set_log 要清: 替身靠"同一键写两次"模拟提交失败, 上一笔保存的记录
  --    会让第一笔 header 写就被拦下 —— 那就测不到"提交那一步"了)
  set_log = {}
  COMMIT_FAIL = true
  local ok3 = cfg.save_poll_norm({ slave = 2, regs = rows(6, 1) })
  COMMIT_FAIL = false
  eq(ok3, false, '提交失败判失败')
  local c3, w3 = cfg.load_poll()
  has(w3, '未提交', '失败后读回必须看 flash 的真实状态, 不许拿 RAM 旧表顶')
  eq(c3 == nil or #(c3.regs or {}) ~= 6, true, '不许把没提交的 6 行读出来')
end

-- ===== 12) 段数必须压在 fskv 大值块预算里 (2026-12-07 真机) =====
-- 现场: 平台 config.apply 落 ds_pull 到 `ds_pull.5 529B` 时 fskv.set 返回 false。
--   不是键不够, 是【值 ≥256B 每个独占一个 4K block, 全片只有 14 个】:
--   60 点按 640B 切 = 6 段 = 6 块, ds_poll + ds_pull 两槽 12 块, 再加残段
--   就溢出了。128 点按 640B 切是 16 段 —— 一槽就超过 14, 根本存不下。
--   所以这条钉的是"段数 ≤ 块预算": 60 点 ≤3 段, 128 点 ≤5 段。
-- ⚠️ 这里用【平台真实那种短点名】(A1/A2…, alias=regN)。rows() 那个把 name
--   撑满 16 字符是为了"贴近现场最坏尺寸", 拿它算块预算会把结论放大一圈
--   (128 行 = 7 段); 块预算要按平台真发的点名算。
local function rows_short(n, base)
  local r = {}
  for i = 1, n do
    r[i] = { addr = (base or 0) + i, count = 1, dtype = 'int32',
             name = 'A' .. i, alias = 'reg' .. ((base or 0) + i) }
  end
  return r
end
do
  local cfg = fresh()
  LIMIT = 2048
  local ok1, e1 = cfg.save_poll({ slave = 1, regs = rows_short(60, 1) })
  eq(ok1, true, '60 点存得下: ' .. tostring(e1))
  local seg60 = keys_of('ds_poll')
  if seg60 > 3 then
    print(string.format('FAIL: 60 点切了 %d 段(每段独占一个 4K 块, 预算 3 段)', seg60)); fails = fails + 1
  end
  -- 另一槽同时存在: 两槽加起来也要给残段留余量
  local ok2, e2 = cfg.save_pull({ slave = 1, regs = rows_short(60, 1) })
  eq(ok2, true, '60 点两槽并存: ' .. tostring(e2))
  local seg_pull = keys_of('ds_pull')
  if seg60 + seg_pull > 8 then
    print(string.format('FAIL: 两槽一共 %d 段, 越过块预算', seg60 + seg_pull)); fails = fails + 1
  end

  local ok3, e3 = cfg.save_infer({ slave = 1, regs = rows_short(128, 1) })
  eq(ok3, true, '128 点存得下: ' .. tostring(e3))
  local seg128 = keys_of('ds_infer')
  -- 短点名下一行落盘约 75B: 128 点 ≈ 9.6KB = 6 段 = 6 块。
  -- 两槽都存 128 点是 12 块 —— 仍在 14 块之内(老 640B 段宽要 16 块, 一槽就爆)。
  if seg128 > 6 then
    print(string.format('FAIL: 128 点切了 %d 段(预算 6 段)', seg128)); fails = fails + 1
  end
end

-- ===== 13) 写一半失败留下的残段必须回收 (2026-12-07 真机) =====
-- 14:17:49 那次失败把 ds_pull 的 header 停在 st=w(n=0), 可 1..4 段已经
--   写进 flash 了。下一次保存读到的 old_n 是 0, 光按 old_n 清 —— 那 4 块
--   永远回不来(每块还是一个 4K block)。所以 st=w 时要扫到 SHARD_CLEAN_MAX。
do
  local cfg = fresh()
  LIMIT = 2048
  -- 造一份"写一半": 先写头(st=w)+若干段, 提交那一下拒绝
  set_log = {}
  COMMIT_FAIL = true
  local okf = cfg.save_pull({ slave = 1, regs = rows(60, 1) })
  COMMIT_FAIL = false
  eq(okf, false, '提交失败判失败(造出 st=w 的半成品)')
  local seg_bad = keys_of('ds_pull')
  if seg_bad < 2 then
    print(string.format('FAIL: 半成品只留下 %d 段, 用例前提没造出来', seg_bad)); fails = fails + 1
  end

  -- 再存一份小的: 残段必须清干净(不能白占块)
  set_log = {}
  local ok2, e2 = cfg.save_pull({ slave = 1, regs = rows(4, 1) })
  eq(ok2, true, '半成品之后还能正常保存: ' .. tostring(e2))
  local seg_ok = keys_of('ds_pull')
  eq(seg_ok, 1, '4 行只有 1 段')
  local stale = 0
  for k, v in pairs(store) do
    local i = tonumber(k:match('^ds_pull%.(%d+)$'))
    if i and i > seg_ok and v ~= '' then stale = stale + 1 end
  end
  eq(stale, 0, 'st=w 留下的残段全清掉了(每段都是一个 4K 块)')
  local c = cfg.load_pull()
  eq(c and #c.regs or -1, 4, '读回来是 4 行(残段没混进来)')
end

-- ===== 14) 块预算顶死时, 写一半留下的残段必须【先】清掉 (2026-12-07 真机) =====
-- 真机 15:13:18: ds_pull 上一份是"写一半"(header st=w, n=0) 却已经占了 3 段
--   = 3 个 4K 块, 新配置第一片就 `fskv.set 拒写(1557B): false`。
--   残段只在【提交之后】清 → 写的时候块已经被它们占着, 永远存不进去。
--   现在 st≠r 时先清(那几段本来就是读不出来的垃圾), 再写新的。
do
  local cfg = fresh()
  LIMIT = 2048
  -- ds_poll 正常存一份(3 段 = 3 块)
  eq(cfg.save_poll({ slave = 1, regs = rows_short(60, 1) }), true, 'ds_poll 存得下')
  -- ds_pull 造一份"写一半": 头 st=w + 若干段
  set_log = {}
  COMMIT_FAIL = true
  cfg.save_pull({ slave = 1, regs = rows_short(60, 1) })
  COMMIT_FAIL = false
  local seg_bad = keys_of('ds_pull')
  if seg_bad < 2 then
    print(string.format('FAIL: 半成品只留下 %d 段, 前提没造出来', seg_bad)); fails = fails + 1
  end
  -- 预算卡死在"当前已占用的大值键数": 不先清残段就一片都写不进去
  local used = 0
  for _, v in pairs(store) do
    if type(v) == 'string' and #v >= 256 then used = used + 1 end
  end
  BIG_LIMIT = used
  set_log = {}
  local ok, err = cfg.save_pull({ slave = 1, regs = rows_short(60, 1) })
  BIG_LIMIT = nil
  eq(ok, true, '块预算顶死时也存得下(残段先清): ' .. tostring(err))
  local c = cfg.load_pull()
  eq(c and #c.regs or -1, 60, '60 行原样读回')
end

-- ===== 15) W:CLRPULL 清槽时, "写一半"的残段也要清 (2026-12-07 真机) =====
-- slot_clear 原来只按 header 里的 n 清, 而写一半的 header n=0 → 那几段
--   一个块都腾不出来(真机: 清完 ds_pull 块数没变, 下一帧还是拒写)。
do
  local cfg = fresh()
  LIMIT = 2048
  set_log = {}
  COMMIT_FAIL = true
  cfg.save_pull({ slave = 1, regs = rows_short(60, 1) })
  COMMIT_FAIL = false
  local seg_bad = keys_of('ds_pull')
  if seg_bad < 2 then
    print(string.format('FAIL: 半成品只留下 %d 段, 前提没造出来', seg_bad)); fails = fails + 1
  end
  local ok = cfg.clear_pull()
  eq(ok, true, 'clear_pull 成功')
  local left = 0
  for k, v in pairs(store) do
    if v ~= '' and k:sub(1, 8) == 'ds_pull.' then left = left + 1 end
  end
  eq(left, 0, '写一半留下的残段全清掉了(每段一个 4K 块)')
end

-- ===== 16) 归一化必须幂等; inplace 失败不许把表留成"没有 regs" (2026-12-07) =====
-- 现场: ctrl 开机路径是 load_pull() 之后再 normalize_poll(cfg, true) 跑第二遍。
--   而 normalize_poll 的 inplace 实现【先把 c 的键全清空】, out.regs 只在最后
--   一行才写回 —— 中途任何一步失败, 调用方那张表就变成"没有 regs 的半份",
--   下游 load_* 命中缓存直接读到 0 行(真机: 配置在, 轮询 0 行)。
--   现在: ① 幂等(已归一化的表再跑一遍不许丢行) ② 失败时把 regs 放回去。
do
  local cfg = fresh()
  LIMIT = 2048
  local rows_in = {}
  for i = 1, 60 do
    rows_in[i] = { addr = i - 1, count = 1, dtype = 'uint16', name = 'A' .. i, alias = 'A' .. i }
  end
  eq(cfg.save_pull({ slave = 1, baud = 9600, interval_ms = 5000, timeout_ms = 500, regs = rows_in }), true, '存 60 点')
  local c = cfg.load_pull()
  eq(c and #(c.regs or {}) or -1, 60, '读回 60 行')
  local n, err = cfg.normalize_poll(c, true)
  eq(n and #(n.regs or {}) or -1, 60, '已归一化的表再归一化一遍: 60 行还在(幂等), err=' .. tostring(err))
  eq(cfg.load_pull() and #(cfg.load_pull().regs or {}) or -1, 60, '再 load_pull 还是 60 行')

  -- inplace 失败: 第 2 行 dtype 非法
  local t = { slave = 1, baud = 9600, interval_ms = 5000, timeout_ms = 500,
              regs = { { addr = 0, count = 1, dtype = 'uint16', name = 'A1', alias = 'A1' },
                       { addr = 1, count = 1, dtype = 'nope',   name = 'B1', alias = 'B1' } } }
  local n2, err2 = cfg.normalize_poll(t, true)
  eq(n2, nil, '非法行必须判失败: ' .. tostring(err2))
  eq(type(t.regs), 'table', 'inplace 失败后表里还得有 regs(不能留成半份)')
  eq(#t.regs, 2, 'regs 原样还在')
end

-- ===== 17) load_pull_head: 只给标量, 不带寄存器表 (2026-12-07) =====
-- 落盘前要拿"当前配置"当 to_poll 的 base, 原来走 load_pull() = 把 3 段全解
--   一遍(60 行 ≈ 20KB+ 连续块), 而那一刻正是池子最紧的时候(第二次下发真机
--   就是这么把 VM 打死的)。to_poll 只读 base 的七个标量, 所以只解 header。
do
  local cfg = fresh()
  LIMIT = 2048
  local rows_in = {}
  for i = 1, 60 do
    rows_in[i] = { addr = i - 1, count = 1, dtype = 'uint16', name = 'A' .. i, alias = 'A' .. i }
  end
  eq(cfg.save_pull({ slave = 3, baud = 19200, interval_ms = 3000, timeout_ms = 250, regs = rows_in }), true, '存 60 点')
  local h = cfg.load_pull_head()
  eq(type(h), 'table', 'load_pull_head 给表')
  eq(h and h.baud, 19200, 'baud 标量在')
  eq(h and h.slave, 3, 'slave 标量在')
  eq(h and h.interval_ms, 3000, 'interval_ms 标量在')
  eq(h and h.timeout_ms, 250, 'timeout_ms 标量在')
  eq(h and h.regs, nil, '不带寄存器表(那 20KB 才是要省的)')
  -- 没写过就回 nil, 不许编一份默认值出来
  local cfg2 = fresh()
  eq(cfg2.load_pull_head(), nil, '空槽回 nil')
end

-- ===== 18) set_boot_mode: idle 不碰配置, platform 清手动槽 (2026-12-07) =====
-- 这条从 svc/cmd 的 W:BOOTMODE 提进了 cfg —— platform 档 60 点在跑时命令层
--   加载不进来, 轻量层 svc/probe 也得能设开机档(现场收尾第一动作)。
--   语义必须与原来一字不差: idle 只改 boot_mode(一个槽都不许清), platform 清 ds_poll。
do
  local cfg = fresh()
  eq(cfg.save_poll({ slave = 1, regs = rows_short(3, 1) }), true, '先存一份手动点表')
  eq(cfg.save_pull({ slave = 1, regs = rows_short(2, 1) }), true, '再存一份平台点表')
  local ok, _e, cleared = cfg.set_boot_mode('idle')
  eq(ok, true, 'set_boot_mode(idle) 成功')
  eq(cfg.load_sys().boot_mode, 'idle', 'boot_mode 写成 idle')
  eq(#cleared, 0, 'idle 一个槽都不清')
  eq(cfg.has_poll_cfg(), true, '手动点表还在')
  eq(cfg.has_pull_cfg(), true, '平台点表还在')
  local ok2, _e2, cleared2 = cfg.set_boot_mode('platform')
  eq(ok2, true, 'set_boot_mode(platform) 成功')
  eq(cfg.load_sys().boot_mode, 'platform', 'boot_mode 写成 platform')
  eq(cleared2 and cleared2[1], 'manual', '清掉的是手动槽')
  eq(cfg.has_poll_cfg(), false, '手动点表清掉了')
  eq(cfg.has_pull_cfg(), true, '平台点表留着(它是平台档要用的)')
  -- 不认识的档: save_sys 折回 idle, 那就得当 idle 处理(不许按入参去清槽)
  local ok3, _e3, cleared3 = cfg.set_boot_mode('bogus')
  eq(ok3, false, '不认识的档直接报错, 不偷偷改成 idle')
  eq(cleared3 == nil or #cleared3 == 0, true, '报错时一个槽都不动')
  eq(cfg.has_pull_cfg(), true, '平台点表没被牵连')
end

if fails > 0 then
  print(string.format('FAIL: %d 个断言不过', fails))
  os.exit(1)
end
print('PASS: cfg 分片 —— 每次分配都在一格内, 半成品读不得, 读不出来不冒充没配过')
