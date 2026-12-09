--[[
iot/vkboxlite.lua —— $vkbox/v1 协议编解码 (纯函数, 不碰 mqtt / sys / 串口)

为什么单独一个模块:
  ① 新协议的报文全是"拼字符串"。60 个点如果先建表再 json.encode,
    临时表 + 编码缓冲要 40K+, 而 manual+60 只剩 17K —— 必崩。
  ② 纯函数才能在 PC 上用【平台真报文】跑单测:
     docs/samples/config-apply-node60.json (11037B, 2026-12-02 真机下发)。
  ③ 传输层还没定 (8883 / WSS), 编解码先独立, 换传输不用动解析。

报文形状 (2026-12-02 实测):
  request  : protocolVersion/requestId/bindingId/credentialVersion/
             operation/issuedAt/expiresAt/payload
  telemetry: protocolVersion/bindingId/messageId/nodeKey/items   ← 没有 operation
  result   : request 的字段 + status/code/appliedVersion/actualRevision

config.apply 有两种形状, 这里都要认:
  节点级 (configSnapshot.targeted=true):
      tsl.properties[] + devices[] + commInterfaces[].name/type/enable
      param.portName / parity:"N"
  网关级 (没有 targeted):
      configSnapshot.deviceTSL[] + commInterfaces[].interfaceName/interfaceType/enabled
      param.serialPort / parity:"none"

内存纪律:
  - 解析用"逐个对象迭代"(一次只吐一个 ~200B 的串), 不攒 60 个对象;
  - 生成用 table.concat 一次成形, 不做 s = s .. x 的二次方增长;
  - 行数据默认走注入的 cfgstore.row (紧凑行 ~165B), 没有注入才退回哈希行。
]]

local M = {}

local byte = string.byte
local sfind = string.find
local ssub = string.sub
local concat = table.concat
local format = string.format

-- ============================================================
-- 1. 基础工具
-- ============================================================

local ESC = {
    [34] = '\\"', [92] = "\\\\", [8] = "\\b", [12] = "\\f",
    [10] = "\\n", [13] = "\\r", [9] = "\\t",
}

-- JSON 字符串(带引号)。协议里 id/name 都是短串, 走不到慢路径
function M.jstr(s)
    if s == nil then return "null" end
    s = tostring(s)
    if not sfind(s, '[%c"\\]') then return '"' .. s .. '"' end
    return '"' .. s:gsub('[%c"\\]', function(c)
        return ESC[byte(c)] or format("\\u%04x", byte(c))
    end) .. '"'
end

-- JSON 数字。NaN/Inf 在 JSON 里非法, 一律 null (平台侧按缺失处理)
function M.jnum(v)
    local t = type(v)
    if t == "number" then
        if v ~= v or v == math.huge or v == -math.huge then return "null" end
        if v == math.floor(v) and v > -1e15 and v < 1e15 then
            return format("%d", v)
        end
        return tostring(v)
    end
    if t == "boolean" then return v and "true" or "false" end
    if t == "string" then return M.jstr(v) end
    return "null"
end

-- requestId: 平台只要求唯一, 32 位以内。时间 + 序号足够
-- ⚠️ 2026-12-08 真机(硬证据): 合同的 idCharset 不含【点】。以前拿 operation 名
--   当前缀, 生成的 "node.register-…" / "config.report-…" 全被平台拒:
--   {"requestId":null,"operation":null,"status":"rejected","code":"INVALID_MESSAGE",
--    "payload":{"message":"requestId 非法 (合同 idCharset)"}}
--   —— 也就是说 node.register / config.report 从来没被受理过, 平台侧
--   declaredRevision/reportedRevision 一直空、syncState 卡 pending_remote 的
--   真正原因就在这一行。(receipt.query 用 rq-receipt 前缀, 没有点, 一直是好的。)
--   统一把非法字符换成 '-': 字母数字/下划线/减号, 和平台自己签的 id 同构。
local _seq = 0
function M.req_id(prefix, now)
    _seq = (_seq + 1) % 65536
    local p = (tostring(prefix or "rq"):gsub("[^%w_%-]", "-"))
    return format("%s-%x-%04x", p, math.floor(now or os.time()), _seq)
end

-- 平台 modbus.dataType <-> 固件 dtype (cfg/util 的词表)
local MB2DT = {
    ushort = "uint16", short = "int16",
    uint = "uint32", uint32 = "uint32",
    int = "int32", int32 = "int32",
    float = "float32", float32 = "float32",
    double = "float64", float64 = "float64",
    ulong = "uint64", uint64 = "uint64",
    long = "int64", int64 = "int64",
}
local DT2MB = {
    uint16 = "ushort", int16 = "short",
    uint32 = "uint", int32 = "int",
    float32 = "float", float64 = "double",
    uint64 = "ulong", int64 = "long",
}
M.MB2DT, M.DT2MB = MB2DT, DT2MB

local PARITY = {
    N = 0, E = 1, O = 2,
    none = 0, even = 1, odd = 2, mark = 2, space = 0,
    ["0"] = 0, ["1"] = 1, ["2"] = 2,
}

-- ============================================================
-- 2. 流式扫描 (不 json.decode)
-- ============================================================

-- 找 "key" 后面的 [ ... ], 返回方括号内部的起止下标。
-- 跳过字符串里的括号, 所以 name 里带 [ ] 也不会错。
function M.find_array(s, key)
    local k = sfind(s, '"' .. key .. '"', 1, true)
    if not k then return nil end
    local lb = sfind(s, "[", k, true)
    if not lb then return nil end
    local i, depth, inq, escp = lb, 0, false, false
    local n = #s
    while i <= n do
        local c = byte(s, i)
        if inq then
            if escp then escp = false
            elseif c == 92 then escp = true
            elseif c == 34 then inq = false end
        else
            if c == 34 then inq = true
            elseif c == 91 then depth = depth + 1
            elseif c == 93 then
                depth = depth - 1
                if depth == 0 then return lb + 1, i - 1 end
            end
        end
        i = i + 1
    end
    return nil
end

-- 迭代区间内的顶层 {...}; 一次只返回一个对象, 解析完就能丢
function M.objects(s, a, b)
    local i, depth, start, inq, escp = a, 0, nil, false, false
    return function()
        while i <= b do
            local c = byte(s, i)
            if inq then
                if escp then escp = false
                elseif c == 92 then escp = true
                elseif c == 34 then inq = false end
            else
                if c == 34 then
                    inq = true
                elseif c == 123 then
                    if depth == 0 then start = i end
                    depth = depth + 1
                elseif c == 125 then
                    depth = depth - 1
                    if depth == 0 and start then
                        local obj = ssub(s, start, i)
                        start = nil
                        i = i + 1
                        return obj
                    end
                end
            end
            i = i + 1
        end
    end
end

-- 取标量字段 (只在短对象上用, 不做完整 JSON 解析)
local function gstr(o, k)
    return o:match('"' .. k .. '"%s*:%s*"([^"]*)"')
end
local function gnum(o, k)
    return tonumber(o:match('"' .. k .. '"%s*:%s*(-?%d+%.?%d*)'))
end
local function gbool(o, k)
    local t = o:match('"' .. k .. '"%s*:%s*(%a+)')
    if t == "true" then return true end
    if t == "false" then return false end
    return nil
end

-- 取嵌套对象 {...} (modbus / param)
local function gobj(o, k)
    local i = sfind(o, '"' .. k .. '"', 1, true)
    if not i then return nil end
    local lb = sfind(o, "{", i, true)
    if not lb then return nil end
    local depth = 0
    for j = lb, #o do
        local c = byte(o, j)
        if c == 123 then
            depth = depth + 1
        elseif c == 125 then
            depth = depth - 1
            if depth == 0 then return ssub(o, lb, j) end
        end
    end
    return nil
end

-- ============================================================
-- 3. 行工厂 (iot.lua 启动时注入 cfgstore.row)
-- ============================================================

local rowf
function M.set_row(fn) rowf = fn end

local function mkrow(addr, count, dtype, name)
    if rowf then return rowf(addr, count, dtype, name, name) end
    return { addr = addr, count = count, dtype = dtype, name = name, alias = name }
end

-- validate_reg 要求 ^%w+$ 且 <=16 字节; 平台的名字可能是中文, 必须兜底
local function safe_name(nm, id, addr)
    if type(nm) == "string" and #nm >= 1 and #nm <= 16 and nm:find("^%w+$") then
        return nm
    end
    if type(id) == "string" and #id >= 1 and #id <= 16 and id:find("^%w+$") then
        return id
    end
    return "reg" .. tostring(addr or 0)
end

-- ============================================================
-- 4. config.apply 解析
-- ============================================================

-- 返回: { ok, targetVersion, baseRevision, takeover, targeted, scope,
--         comm = {name,type,enable,port,baud,databits,stopbits,parity,unitId,timeout},
--         devices = { {name,protocol,comm,addr,tslName,pollPeriod}, ... },
--         props = { <紧凑行> }, props_n = 60,
--         poll = {period, offline} }
function M.parse_config_apply(body)
    if type(body) ~= "string" or #body < 2 then return nil, "empty body" end

    local out = {
        targetVersion = tonumber(body:match('"targetVersion"%s*:%s*(%d+)')) or 0,
        baseRevision = tonumber(body:match('"baseRevision"%s*:%s*(%d+)')) or 0,
        takeover = (body:match('"takeover"%s*:%s*(%a+)') == "true"),
        targeted = (body:match('"targeted"%s*:%s*(%a+)') == "true"),
        scope = {},
        devices = {},
        props = {},
        props_n = 0,
    }

    -- scope: ["node:VL20061117001-1"]
    local sa, sb = M.find_array(body, "scope")
    if sa then
        for v in body:sub(sa, sb):gmatch('"([^"]*)"') do out.scope[#out.scope + 1] = v end
    end

    -- 通信接口: 节点级用 name/type/enable, 网关级用 interfaceName/...
    local ca, cb = M.find_array(body, "commInterfaces")
    if ca then
        for obj in M.objects(body, ca, cb) do
            local pa = gobj(obj, "param") or ""
            local en = gbool(obj, "enable")
            if en == nil then en = (gnum(obj, "enabled") == 1) end
            out.comm = {
                name = gstr(obj, "name") or gstr(obj, "interfaceName"),
                type = gstr(obj, "type") or gstr(obj, "interfaceType"),
                enable = en,
                port = gstr(pa, "portName") or gstr(pa, "serialPort"),
                baud = gnum(pa, "baudRate"),
                databits = gnum(pa, "dataBits"),
                stopbits = gnum(pa, "stopBits"),
                parity = PARITY[gstr(pa, "parity") or ""],
                unitId = gnum(pa, "unitId"),
                timeout = gnum(pa, "timeout"),
            }
            break
        end
    end

    -- 采集接口 (只有网关级带轮询参数)
    local coa, cob = M.find_array(body, "collInterfaces")
    if coa then
        for obj in M.objects(body, coa, cob) do
            out.poll = { period = gnum(obj, "pollPeriod"), offline = gnum(obj, "offlinePeriod") }
            break
        end
    end

    -- 设备 (节点级才有)
    local da, db = M.find_array(body, "devices")
    if da then
        for obj in M.objects(body, da, db) do
            out.devices[#out.devices + 1] = {
                name = gstr(obj, "name"),
                protocol = gstr(obj, "protocol"),
                comm = gstr(obj, "comm"),
                addr = gstr(obj, "addr"),
                tslName = gstr(obj, "tslName"),
                pollPeriod = gnum(obj, "pollPeriod"),
            }
        end
    end

    -- 点表: 节点级 tsl.properties[] / 网关级 deviceTSL[]
    local pa, pb = M.find_array(body, "properties")
    if not pa then pa, pb = M.find_array(body, "deviceTSL") end
    if pa then
        local slave0 = out.comm and out.comm.unitId or 1
        for obj in M.objects(body, pa, pb) do
            local mb = gobj(obj, "modbus") or ""
            local addr = tonumber(mb:match('"address"%s*:%s*(%d+)'))
            if addr then
                local qty = tonumber(mb:match('"quantity"%s*:%s*(%d+)')) or 1
                local mbt = mb:match('"dataType"%s*:%s*"([%w_]+)"')
                local dtype = MB2DT[mbt] or "uint16"
                local id = gstr(obj, "id")
                local nm = safe_name(gstr(obj, "name"), id, addr)
                out.props[#out.props + 1] = mkrow(addr, qty, dtype, nm)
                out.props_n = out.props_n + 1
            end
        end
        -- 节点级没有 unitId 时, 用 devices[0].addr 当从站号
        if not out.comm then out.comm = {} end
        if not out.comm.unitId then
            out.comm.unitId = tonumber(out.devices[1] and out.devices[1].addr) or slave0
        end
    end

    if out.props_n == 0 then return out, "no properties" end
    return out
end

-- 把解析结果折成 cfg.normalize_poll 能吃的表
-- base: 当前 poll 配置(取缺省值用), 可为 nil
function M.to_poll(p, base)
    base = base or {}
    local c = p.comm or {}
    local d = p.devices and p.devices[1]
    local period = (p.poll and p.poll.period) or (d and d.pollPeriod)
    return {
        baud = c.baud or base.baud,
        databits = c.databits or base.databits,
        stopbits = c.stopbits or base.stopbits,
        parity = c.parity or base.parity,
        slave = tonumber(d and d.addr) or c.unitId or base.slave,
        interval_ms = period and (period * 1000) or base.interval_ms,
        timeout_ms = base.timeout_ms,
        regs = p.props,
    }
end

-- ============================================================
-- 5. topic
-- ============================================================

local BASE = "$vkbox/v1/b/"

-- kind: request / response / command / result / telemetry
function M.topic(bindingId, ver, kind, extra)
    local t = BASE .. tostring(bindingId) .. "/c/" .. tostring(ver) .. "/" .. kind
    if extra then return t .. "/" .. extra end
    return t
end

-- ============================================================
-- 6. 报文生成
-- ============================================================

-- 统一信封。payload 必须是【已经拼好的 JSON 串】
function M.envelope(op, ctx, payload)
    local now = math.floor(ctx.now or os.time())
    local ttl = ctx.ttl or 300
    return concat({
        '{"protocolVersion":1,"requestId":', M.jstr(ctx.reqId or M.req_id(op, now)),
        ',"bindingId":', M.jstr(ctx.bindingId),
        ',"credentialVersion":', format("%d", ctx.credentialVersion or 1),
        ',"operation":', M.jstr(op),
        ',"issuedAt":', format("%d", now),
        ',"expiresAt":', format("%d", now + ttl),
        ',"payload":', payload or "{}", "}",
    })
end

-- config.report 的【请求】体 —— ⚠️ 2026-12-08 真机+PC 实测改正
--
-- 之前这里拼的是【平台应答】的那套键(reportedRevision/desiredVersion/
--   desiredFingerprint/desiredGeneration/locallyModified), 平台虽然回
--   applied/OK, 但设备侧版本号从来没送到 —— 平台那边 reportedRevision 一直
--   是空的, syncState 卡在 pending_remote。
-- 文档(第三方 Modbus RTU 网关接入 dz.voltkun.com)要求的是:
--   {preconfigurationSupported, actualRevision, appliedVersion, resources, generation}
-- 2026-12-08 PC 实测(设备凭证, 同一 binding):
--   改成这套字段后平台应答 payload.reportedRevision=1001、locallyModified
--   随着 appliedVersion 变 —— 说明平台只认 appliedVersion(和 desiredVersion 比)。
--   所以 actualRevision 报【我们自己的内容版本】, appliedVersion 报【平台下发
--   的 targetVersion】(应用成功后由调用方写进 binding)。
function M.payload_config_report(r)
    r = r or {}
    return concat({
        '{"preconfigurationSupported":true',
        ',"actualRevision":', format("%d", r.actualRevision or 0),
        ',"appliedVersion":', format("%d", r.appliedVersion or 0),
        ',"resources":[]',
        ',"generation":', format("%d", r.generation or 0),
        "}",
    })
end

-- receipt.query: 问平台"我报的数据你到底收到没有"(文档第 8 步, 可选)。
--   应答里有 lastTelemetryAt / historyState / nodes[].state —— 现场排"平台
--   收不到数据"最省事的一条证据。帧很小(150B), 连上后发一次就够。
function M.frame_receipt_query(ctx, now)
    local n = math.floor(now or os.time())
    return concat({
        '{"protocolVersion":1,"requestId":', M.jstr(ctx.reqId or M.req_id("rq-receipt", n)),
        ',"bindingId":', M.jstr(ctx.bindingId),
        ',"credentialVersion":', format("%d", ctx.credentialVersion or 1),
        ',"operation":"receipt.query"',
        ',"issuedAt":', format("%d", n),
        ',"expiresAt":', format("%d", n + 300),
        ',"payload":{}}',
    })
end

-- node.register 的【整帧】: envelope + payload 一次拼包。
-- ⚠️ 2026-12-07(真机 60 点): 原来是 payload_node_register() 拼一个 8KB 串,
--   envelope() 再包一层又拼一个 8KB 串 —— 峰值要 16KB 连续块, 而平台档开机的
--   池子里常常拿不到(日志: E/mem alloc 8101 失败), 于是 node.register 永远
--   发不出去, 平台一直看到 rows=0。现在把信封头、payload 头、60 行碎片、
--   信封尾放进同一张 parts 表, 只 table.concat 一次(峰值 = 最终那一份)。
--   ⚠️ 拼出来的字节必须和 "payload_node_register + envelope" 完全一致,
--   单测里逐字节比对, 不许漂。
function M.frame_node_register(op, ctx, node)
    local rows = node.rows or {}
    local rev = node.revision or ""
    local slave = node.slaveAddr or 1
    local now = math.floor(ctx.now or os.time())
    local ttl = ctx.ttl or 300
    local p = {
        '{"protocolVersion":1,"requestId":', M.jstr(ctx.reqId or M.req_id(op, now)),
        ',"bindingId":', M.jstr(ctx.bindingId),
        ',"credentialVersion":', format("%d", ctx.credentialVersion or 1),
        ',"operation":', M.jstr(op),
        ',"issuedAt":', format("%d", now),
        ',"expiresAt":', format("%d", now + ttl),
        ',"payload":{"nodes":[{"nodeKey":', M.jstr(node.nodeKey),
        ',"deviceName":', M.jstr(node.deviceName or node.nodeKey),
        ',"endpoint":{"commName":', M.jstr(node.commName or "rtu1"),
        ',"slaveAddr":', M.jstr(tostring(slave)), "}",
        ',"source":"platform","owner":"platform","acquisition":"active"',
        ',"capabilities":["telemetry","write"]',
        ',"revision":', M.jstr(rev),
        ',"model":{"tslName":', M.jstr(node.tslName or node.nodeKey),
        ',"modelKey":', M.jstr(node.nodeKey),
        ',"revision":', M.jstr(rev),
        ',"properties":[',
    }
    for i = 1, #rows do
        local r = rows[i]
        local mbdt = DT2MB[r.dtype] or "ushort"
        if i > 1 then p[#p + 1] = "," end
        p[#p + 1] = '{"id":'
        p[#p + 1] = M.jstr(r.name)
        p[#p + 1] = ',"name":'
        p[#p + 1] = M.jstr(r.name)
        p[#p + 1] = ',"dataType":'
        p[#p + 1] = M.jstr(mbdt)
        p[#p + 1] = ',"modbus":{"slave":'
        p[#p + 1] = format("%d", slave)
        p[#p + 1] = ',"address":'
        p[#p + 1] = format("%d", r.addr)
        p[#p + 1] = ',"quantity":'
        p[#p + 1] = format("%d", r.count or 1)
        p[#p + 1] = ',"functionCode":3,"dataType":'
        p[#p + 1] = M.jstr(mbdt)
        p[#p + 1] = "}}"
    end
    p[#p + 1] = "]}}]}}"
    return concat(p)
end

-- node.register: rows 是紧凑行数组; revision 由调用方算(内容哈希或版本号)
function M.payload_node_register(node)
    local rows = node.rows or {}
    local rev = node.revision or ""
    local slave = node.slaveAddr or 1
    local p = {
        '{"nodes":[{"nodeKey":', M.jstr(node.nodeKey),
        ',"deviceName":', M.jstr(node.deviceName or node.nodeKey),
        ',"endpoint":{"commName":', M.jstr(node.commName or "rtu1"),
        ',"slaveAddr":', M.jstr(tostring(slave)), "}",
        ',"source":"platform","owner":"platform","acquisition":"active"',
        ',"capabilities":["telemetry","write"]',
        ',"revision":', M.jstr(rev),
        ',"model":{"tslName":', M.jstr(node.tslName or node.nodeKey),
        ',"modelKey":', M.jstr(node.nodeKey),
        ',"revision":', M.jstr(rev),
        ',"properties":[',
    }
    for i = 1, #rows do
        local r = rows[i]
        local mbdt = DT2MB[r.dtype] or "ushort"
        if i > 1 then p[#p + 1] = "," end
        p[#p + 1] = '{"id":'
        p[#p + 1] = M.jstr(r.name)
        p[#p + 1] = ',"name":'
        p[#p + 1] = M.jstr(r.name)
        p[#p + 1] = ',"dataType":'
        p[#p + 1] = M.jstr(mbdt)
        p[#p + 1] = ',"modbus":{"slave":'
        p[#p + 1] = format("%d", slave)
        p[#p + 1] = ',"address":'
        p[#p + 1] = format("%d", r.addr)
        p[#p + 1] = ',"quantity":'
        p[#p + 1] = format("%d", r.count or 1)
        p[#p + 1] = ',"functionCode":3,"dataType":'
        p[#p + 1] = M.jstr(mbdt)
        p[#p + 1] = "}}"
    end
    p[#p + 1] = "]}}]}"
    return concat(p)
end

-- telemetry 是独立帧(没有 operation/requestId)
function M.telemetry(ctx, nodeKey, items)
    local now = math.floor(ctx.now or os.time())
    local p = {
        '{"protocolVersion":1,"bindingId":', M.jstr(ctx.bindingId),
        ',"messageId":', M.jstr(ctx.messageId or M.req_id("msg", now)),
        ',"nodeKey":', M.jstr(nodeKey),
        ',"items":[',
    }
    for i = 1, #items do
        local it = items[i]
        if i > 1 then p[#p + 1] = "," end
        p[#p + 1] = '{"id":'
        p[#p + 1] = M.jstr(it.id)
        p[#p + 1] = ',"value":'
        p[#p + 1] = M.jnum(it.value)
        p[#p + 1] = ',"sampledAt":'
        p[#p + 1] = format("%d", it.sampledAt or now * 1000)
        p[#p + 1] = ',"quality":"good"}'
    end
    p[#p + 1] = "]}"
    return concat(p)
end

-- config.apply / semantic.apply 回执
-- ⚠️ 2026-12-07: r.generation 给了就【顶层和 payload 各带一份】。平台那条
--   semantic.apply 帧里带 payload.generation, 回执把它原样带回去 —— 平台
--   到底看哪个字段我们没有文档(实测 config.apply 那条回执平台一个字段都不认),
--   带两份不花钱, 省得再来一轮"猜字段"。
function M.result(ctx, r)
    r = r or {}
    local gen = ""
    if r.generation ~= nil then
        gen = ',"generation":' .. format("%d", tonumber(r.generation) or 0)
    end
    return concat({
        '{"protocolVersion":1,"requestId":', M.jstr(ctx.requestId),
        ',"bindingId":', M.jstr(ctx.bindingId),
        ',"credentialVersion":', format("%d", ctx.credentialVersion or 1),
        ',"operation":', M.jstr(ctx.operation or "config.apply"),
        ',"status":', M.jstr(r.status or "applied"),
        ',"code":', M.jstr(r.code or "OK"),
        ',"appliedVersion":', format("%d", r.appliedVersion or 0),
        ',"actualRevision":', format("%d", r.actualRevision or 0),
        gen,
        ',"payload":{"outcome":', M.jstr(r.outcome or r.status or "applied"),
        ',"failureDetail":', M.jstr(r.detail or ""),
        (r.generation ~= nil and (',"generation":' .. format("%d", tonumber(r.generation) or 0)) or ""),
        "}}",
    })
end

-- 内容版本号: 行表的稳定哈希 (不依赖 crypto, 设备上没有)
-- 只用于 config.report / node.register 的 revision 字段, 碰撞概率不重要
-- 注: 不用 ~ (Lua 5.1 没有位运算), 用乘加取模, 5.1/5.3 都能跑
--
-- ⚠️ 2026-12-04 真机: 这个函数在 32 位设备上【必然抛错】。
--   Air780EP 是 32 位, LUA_INTEGER 是 int32 —— 2166136261 和 4294967291
--   都放不下整数常量, 于是这段运算全程走 double; 而 double 的 %
--   (a - floor(a/b)*b) 会带出小数尾巴, string.format("%08x", 带小数的数)
--   直接报 "number has no integer representation"。
--   现场症状: platform 档的 node.register 一直发不出去, 日志里每秒一行
--   "platform tick error: bad argument #2 to '?'"。
--   所以: 自己转十六进制, 一点不依赖 %x 对浮点的处理。
local HEXD = "0123456789abcdef"

local function to_hex8(n)
    n = math.floor(n) % 4294967296
    local s = ""
    for _ = 1, 8 do
        local d = n % 16
        s = string.sub(HEXD, d + 1, d + 1) .. s
        n = math.floor(n / 16)
    end
    return s
end

function M.revision(rows)
    local h = 2166136261
    for i = 1, #rows do
        local r = rows[i]
        local s = tostring(r.addr) .. ":" .. tostring(r.count) .. ":" .. tostring(r.dtype) .. ":" .. tostring(r.name)
        for j = 1, #s do
            h = (h * 131 + byte(s, j)) % 4294967291
        end
    end
    return to_hex8(h)
end

return M
