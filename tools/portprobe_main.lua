-- 端口探针：只回答一个问题 —— 设备侧能不能连上平台 broker。
--
-- 用法：先跑 tools\gen_port_probe.ps1 生成 .local\portprobe\main.lua（凭证从
--       .local\pair_*.json 注入，不进仓库），把 .local\portprobe 当成脚本目录烧进去。
--
-- 会依次试：
--   1883 明文   —— 老固件的默认端口，如果通，设备今天就能连，不用等 8883
--   8883 裸 TLS —— 平台文档给的地址是 wss://，但 8883 是设备端唯一可行的 TLS 路
--
-- 日志里只看 PROBE 开头的行：
--   RESULT 1883 CONACK_OK          → 端口通、凭证也认
--   RESULT 1883 ERROR conack       → 端口通，但平台拒绝（凭证/ACL 问题）
--   RESULT 1883 TIMEOUT_25s        → 端口不通（网络或平台没开）
--   8883 同理
--
-- 注意：这是独立脚本，烧进去会覆盖应用；测完请重烧 build\lua_burn_prod。

PROJECT = "portprobe"
VERSION = "1.0.0"

local sys = require "sys"
-- sysplus 也不用 require：本固件的 mqtt 直接可用（应用里同样没有 require sysplus）

-- mqtt 是核心库，不能 require（LuaTools 合并会报「多余的 require "mqtt"」）
local MQTT = mqtt

-- 下面 4 个值由 gen_port_probe.ps1 注入
local HOST = "__HOST__"
local CLIENT_ID = "__CLIENTID__"
local USER = "__USERNAME__"
local PASS = "__SECRET__"

local function plog(...)
    log.info("PROBE", ...)
end

local function wait_net()
    for i = 1, 12 do
        local st = -1
        local csq = -1
        if mobile then
            if mobile.status then st = mobile.status() end
            if mobile.csq then csq = mobile.csq() end
        end
        plog("net", "status=" .. tostring(st), "csq=" .. tostring(csq))
        if st == 1 then return true end
        sys.wait(5000)
    end
    return false
end

local function try_port(port, ssl)
    plog("=== try " .. HOST .. ":" .. port .. " ssl=" .. tostring(ssl))
    collectgarbage("collect")

    local state = { done = false }
    local cli = MQTT.create(nil, HOST, port, ssl)
    if not cli then
        plog("RESULT", port, "CREATE_FAIL")
        return
    end

    cli:auth(CLIENT_ID, USER, PASS)
    pcall(function() cli:keepalive(60) end)
    pcall(function() cli:autoreconn(false) end)

    cli:on(function(_c, event, data, payload)
        if event == "conack" then
            state.done = true
            plog("RESULT", port, "CONACK_OK")
        elseif event == "error" then
            state.done = true
            plog("RESULT", port, "ERROR", tostring(data))
        elseif event == "disconnect" then
            state.done = true
            plog("RESULT", port, "DISCONNECT", tostring(data))
        elseif event == "recv" then
            plog("recv", tostring(data), tostring(payload):sub(1, 96))
        end
    end)

    local ok, err = pcall(function() cli:connect() end)
    if not ok then
        plog("RESULT", port, "CONNECT_CALL_FAIL", tostring(err))
        pcall(function() cli:close() end)
        return
    end

    local waited = 0
    while not state.done and waited < 25000 do
        sys.wait(200)
        waited = waited + 200
    end
    if not state.done then
        plog("RESULT", port, "TIMEOUT_25s")
    end
    pcall(function() cli:close() end)
    sys.wait(1000)
end

sys.taskInit(function()
    sys.wait(3000)
    plog("boot", "host=" .. HOST, "user=" .. USER)
    if not MQTT then
        plog("FATAL", "mqtt 核心库不可用")
        return
    end
    local netok = wait_net()
    plog("net ready=" .. tostring(netok))

    try_port(1883, false)
    try_port(8883, true)

    plog("=== done（测完请重烧 VKBoxLite） ===")
end)

sys.run()
