# `$vkbox/v1` 统一配对协议 vs 现固件 — 差距清单

> 依据：`D:\Downloads\第三方网关接入dz-MQTT交互指南-2026-12-01.md`
> 结论时间：2026-12-02
> 状态：**只做分析，未改固件**（有 3 个阻塞项要先拍板）

---

## 0. 一句话结论

这不是"hello 改几个字段"，是**整套接入协议替换**：

```
现在:  连 MQTT(SN+密码) → hello 自述 → 等平台推 ConfigSnapshot → 轮询 → U4 上报
新协议: HTTPS 领票 → prepare(临时连接) → activate(候选连接) → 正式连接
        → config.report → node.register → telemetry → 处理 config.apply
```

`hello` 这个环节在新协议里**没有对应物**，直接删除。三条硬阻塞：

| # | 阻塞 | 后果 |
|---|---|---|
| 1 | **平台只发 `wss://`，固件 MQTT 库不支持 WebSocket**；8883 从本机网络不可达（待换网络复测） | 传输层没定，写多少代码都上不了真机 |
| 2 | **内存不够**：node.register 60 点要 ~25KB 连续块，现在只剩 17K | 必须先把瘦身做完 |
| 3 | **老设备兼容性未定** | 决定要不要双协议并存，直接影响工作量 |

---

## 1. 传输层实测（2026-12-02，从开发机直连）

| 目标 | 结果 |
|---|---|
| `dz.voltkun.com:443` TLS | ✅ TLS1.3，LE 证书 `CN=voltkun.com`（签发 `YE1`），2027-01-09 到期 |
| `wss://dz.voltkun.com/mqtt` | ✅ `HTTP/1.1 101 Switching Protocols`，`sec-websocket-protocol: mqtt` |
| `dz.voltkun.com:8883` TLS1.3 | ❌ 20s 无 ServerHello（TCP 能连上，之后黑洞） |
| `dz.voltkun.com:8883` TLS1.2 | ❌ 同样超时 |
| `dz.voltkun.com:8883` 明文 MQTT CONNECT | ❌ 6s 无任何响应（不是"明文监听"） |
| `dz.voltkun.com:1883` | ✅ TCP 通（但文档明确平台不再接受明文） |
| `POST /prod-api/iot/gateway/activation/claim` | ✅ HTTP 200 `code=200`，返回 `ticketInfoJson`（SN 备案后复测通过，12-02） |

### 1.1 端到端实测（电脑直连，不经过设备）

`tools/mqtt_probe.js` 跑通了前两步：

```
claim  → ticketId=vkbox-pair-xxx  expectedSn=VL20061117001  expiresIn=900s
         brokerUrl = wss://dz.voltkun.com/mqtt        ← 平台只发 WSS
WSS    → 101 Switching Protocols (subprotocol=mqtt)
CONNECT→ CONNACK rc=0（账号 tkt_{ticketId} / ticketSecret 被接受）
SUBSCRIBE → SUBACK rc=1
prepare → status=applied code=OK，返回候选凭证：
          bindingId        = c7fa4a07-52d8-4546-a47f-9ceeec27246e
          clientId         = vkbox-c7fa4a07-...-c1
          username         = gwc_VL20061117001_v1
          secret           = 32 位
          gatewayAssetId   = 2027
          candidateExpiresAtSec ≈ 30 分钟
```

结论：**协议本身是通的，票据/账号/topic 权限都没问题。** 剩下的问题只有一个：
设备怎么连上 WSS（或者平台开 8883）。

### 1.2 数据面实测（已全部跑通，`tools/pair_probe.js`）

| 操作 | 报文 | 结果 |
|---|---|---|
| `activate` | 小 | `status=applied`，`bindingState=active`，`bindingRevision=2` |
| `config.report` | 345B 回包 | `applied`，`reportedRevision=0`，`desiredVersion=null`（平台无预配） |
| `node.register`（60 点，完整字段） | **15372B** | `applied`，`nodeKey=nk-1` 状态 `registered`，`platformSn=VL20061117001-1` |
| `node.register`（60 点，**精简字段**） | **8412B** | `applied`，revision 变化 → **平台接受精简写法** |
| `telemetry`（60 items） | **4128B** | 无回包；`receipt.query` 显示 `lastTelemetryAt` 更新、`historyState=saved` |
| `receipt.query` | — | `nodes[].state=registered` |

**重要结论**：

1. **60 个点可以一条报文注册**（15.4KB 完整 / 8.4KB 精简），不需要拆包。
   精简写法去掉 `valueType/unit/decimals/source/byteOrder/signed/scale/offset`
   后平台照样收 —— 固件按精简写，省 7KB。
2. **`prepare` 不能重复**：第二次会回
   ```json
   {"status":"rejected","code":"CANDIDATE_EXISTS","payload":{"message":"已有未完成候选绑定, 先激活或取消"}}
   ```
   固件**必须把候选凭证落盘并续做 activate**，否则要等候选过期（~30 分钟）才能重来。
   文档没写"取消"操作，需要问平台有没有 cancel。
3. 平台回包走 `.../response`，topic 是 `$vkbox/v1/b/{bindingId}/c/{credentialVersion}/...`，
   `credentialVersion` 会随 renew 变 —— 拼 topic 时必须用**当前**版本号，不能写死。

> 本次测试已把 SN `VL20061117001` 正式绑定到
> `bindingId=c7fa4a07-52d8-4546-a47f-9ceeec27246e`（`gatewayAssetId=2027`），
> 凭证存在 `.local/pair_VL20061117001.json`（已 gitignore）。
> 以后设备要连，要么用这份凭证（带外交付），要么让平台重置绑定后重新配对。

### 1.3 ACL 实测：老 topic 一律不可用，越权订阅/发布直接踢连接

用新凭证（`gwc_VL20061117001_v1`）试老协议 topic：

| 动作 | 结果 |
|---|---|
| SUBSCRIBE `/sys/thing/gw/config/get/{sn}` | ❌ 连接被关闭（MQTT close 1005），不是回 `0x80` |
| SUBSCRIBE `$vkbox/v1/b/{id}/c/1/command` | ✅ `rc=1` |
| PUBLISH `/sys/thing/gw/config/hello/{sn}`（`onboardingMode=platform`） | ❌ 连接被关闭（1005） |
| SUBSCRIBE 通配 `$vkbox/v1/b/{id}/c/+/command` | ❌ 连接被关闭（1005） |

结论：

1. **新凭证的 ACL 只放行 `$vkbox/v1/b/{bindingId}/...` 和配对 topic**，
   老协议 `/sys/thing/gw/...` 一条都不通 —— 想"新连接 + 老 topic"混着用是不可能的。
2. **越权不是返回 SUBACK 0x80，而是直接断连接**。固件里 topic 拼错一个字符
   就会变成"连上→订阅→被踢→重连"的死循环，且日志里只看到断线。
   所有 topic 必须由常量拼，且上线前逐条核对。

### 1.4 已解：点「发布配置」后 `config.apply` 下发（但快照里没有点表）

之前 `desiredVersion` 一直是 `null`，不是 binding 挂错，而是**平台侧没点「发布配置」**。
指南第 53–55 行写的就是这个动作。12-02 05:00:26 点了之后立刻收到：

```json
{"operation":"config.apply","requestId":"c534ca2e…",
 "payload":{"targetVersion":12,"baseRevision":0,"scope":["node:1"],
 "configSnapshot":{
   "version":"1.0.0","timestamp":1796187626809,
   "commInterfaces":[{"interfaceName":"1","interfaceType":"mbRTUClient","sortOrder":0,"enabled":1,
     "param":{"parity":"none","unitId":1,"timeout":3000,"baudRate":"9600",
              "dataBits":"8","stopBits":"1","serialPort":"1"}}],
   "collInterfaces":[{"collIndex":0,"collInterfaceName":"1","commInterfaceName":"1",
     "pollPeriod":1,"offlinePeriod":300,"retryMaxCnt":0,"enabled":"1"}],
   "deviceTSL":[], "reportServices":[]},
 "deleteResourceIds":[]}}
```

**结论：**

1. 下行链路完全通，配置能推到设备。
2. 但这份快照里 **`deviceTSL` 是空数组** —— 只有 1 个串口（9600/8/N/1、unitId=1）
   和轮询参数（pollPeriod=1s、offlinePeriod=300s），**没有任何设备/点位表**。
   平台 UI 上"配了"的 60 个点没有进这份配置。
3. 平台实际字段名与指南示例**不一致**，固件解析必须按实际报文写，不能照文档抄：

   | 指南 | 平台实际下发 |
   |---|---|
   | `commInterfaces[].name/type/enable` | `interfaceName/interfaceType/enabled` |
   | `param.portName` / `parity:"N"` | `param.serialPort` / `parity:"none"` |
   | `tsl.properties[]` | `deviceTSL[]` |
   | `devices[]` | 本次为空（字段都没出现） |

4. 另一个坑：**QoS1 必须回 PUBACK**。探针一开始没回，平台把同一条
   `config.apply` / `config.report` 回包**每 30 秒重投一次**，重投了十几遍。
   固件侧同样必须回 PUBACK，否则会一直收到同一条命令。

### 1.5 为什么 `deviceTSL` 是空的（平台后台实测）

用测试账号登进 `dz.voltkun.com` 查后台接口，结论很清楚：

| 查询 | 结果 |
|---|---|
| `GET /devcom/gateway/2027` | `connectionMode="unified"`、`productId=10`、`deviceId=102414` |
| `GET /devcom/gateway-config/2027` | `configId=14`、`deviceTslList=[]`、`collInterfaces[0].deviceNodes=[]` |
| `GET /iot/model/list?productId=185` | **60 条** A1..A60，`slave=1`、`address=0..59`、`FC3`、`uint16`，`createBy="vkbox-pairing"` |
| `GET /devcom/config-sync/nodes?productId=185` | `platformOwned=0, gatewayOwned=0, unowned=60, owner=null` |
| `GET /modbus/profiles/product/185` | `mode="legacy"`, `profiles=[]`, `runtimeEnabled=false` |

也就是说：

1. **60 个点确实在平台上**（产品 185 的产品模型里），是 `node.register` 自动建的；
2. 但平台把它们标成 **`unowned`（未归属）**，网关配置（configId 14）里
   `deviceTslList` 和 `deviceNodes` 都是空的；
3. 所以「发布配置」生成的快照自然没有点表。

平台为此有一套「点位配置双向同步」接口：

| 接口 | 作用 |
|---|---|
| `POST /devcom/config-sync/nodes/{nodeKey}/takeover` | **平台接管节点采集面**（点位变成平台所有 → 才会下发） |
| `POST /devcom/config-sync/nodes/{nodeKey}/release` | 释放节点采集面给网关（改回网关所有） |
| `POST /devcom/config-sync/gateways/{gatewayId}/reconcile` | 立即对账 |
| `POST /devcom/gateway-config/{configId}/publish` | 下发配置到网关 |

→ **缺的一步就是「接管」**：平台侧要先对 `nk-1` 点一次「平台接管」，
点位才会进平台配置，再下发才会带点表。

### 1.6 已打通：takeover → 11037B `config.apply`（60 点全在）

管理员给测试账号开权限后**必须重新登录**才刷新（RuoYi 权限缓存在会话里），
重新登录后 `POST /devcom/config-sync/nodes/nk-1/takeover` 传 `{"productId":185}`：

```json
{"code":200,"data":{"nodeKey":"nk-1","takenOver":60,"generation":1,
 "identifiers":["A1",..."A60"],
 "publish":{"sent":true,"code":"OK",
   "message":"已按合同 config.apply 命令发布 (快照内嵌, 非 URL)",
   "requestId":"230d38b1305d4f358bf7dc474914d2a1"}}}
```

**接管会自动触发一次下发**，不用再点「发送配置到网关」。设备侧立刻收到
`11037B` 的 `config.apply`，原文存 `docs/samples/config-apply-node60.json`：

```json
{"operation":"config.apply",
 "payload":{"targetVersion":1,"baseRevision":12,
  "scope":["node:VL20061117001-1"],
  "configSnapshot":{
    "targeted":true,
    "tsl":{"name":"ts_point_VL20061117001-1","properties":[
      {"id":"A1","name":"A1","dataType":"integer","isReadonly":true,"unit":"","decimals":0,
       "modbus":{"slave":1,"address":0,"quantity":1,"functionCode":3,"dataType":"ushort"}},
      ... 共 60 条 ...
    ]},
    "commInterfaces":[{"name":"rtu__dev_ttyS1","type":"mbRTUClient","enable":true,
      "param":{"name":"/dev/ttyS1","portName":"/dev/ttyS1","baudRate":9600,
               "dataBits":8,"stopBits":1,"parity":"N"}}],
    "devices":[{"name":"VL20061117001-1","protocol":"modbus",
      "comm":"rtu__dev_ttyS1","addr":"1","tslName":"ts_point_VL20061117001-1"}]
  },
  "deleteResourceIds":[],"takeover":true}}
```

回 `result`（`status=applied, appliedVersion=1, actualRevision=12`）后，
平台 `publish-status` 变成 `网关已应用 (actualRevision=12)`。

### 1.7 关键：`config.apply` 有**两种形状**，固件必须都认

| | 网关级（物模型未配置时） | 节点级（takeover 后，实际下发） |
|---|---|---|
| 触发 | 「发送配置到网关」 | `config-sync/.../takeover` |
| 标记 | 无 `targeted` | `configSnapshot.targeted=true` |
| 串口字段 | `interfaceName/interfaceType/enabled` | `name/type/enable` |
| 串口参数 | `param.serialPort` / `parity:"none"` | `param.portName` / `parity:"N"` |
| 点表 | `deviceTSL[]`（空） | `tsl.properties[]`（60 条） |
| 设备 | 无 `devices` | `devices[]`（含 `comm/addr/tslName`） |
| 与官方指南 | **不一致** | **完全一致** |

→ 固件按**节点级**这条写解析（和指南一致），同时兼容网关级的字段别名，
否则平台哪天改成网关级下发就又解析不了。

### 1.8 平台侧还有两个尾巴

1. **网关级「物模型」仍是空的**：`/devcom/gateway/config/2027` 页面里
   `①通信接口 已配置`、`②采集接口 已配置`、**`③物模型 未配置`**、`④上报服务 未配置`。
   takeover 只写了**节点级**点表，没写网关级 `deviceTslList`。
2. **`config-sync` 仍是 `pending_remote` / `lastAckedGeneration=0`**：我们回的
   `result` 里只有 `appliedVersion/actualRevision`（和指南一致），没有
   `generation`，所以平台的对账状态没闭合。需要问平台：代次回执到底走
   `result.payload.generation` 还是 `config.report` 里带？

> ⚠️ **测试口径**：以上全部是**开发机（Windows）直连**，不经过 Air780EP、不经过 4G。
> 所以 8883 的结果只代表"这台电脑的网络出口"。如果是本地网络/运营商封 8883，
> 现象也会是"TCP 能连、TLS 无响应"（透明代理常见行为）。**需要在另一个网络
> （手机热点）复测一次**，才能断定是平台没开还是本地被墙。

**关键矛盾**：现固件用 LuatOS `mqtt.create(host, port, ssl)`，它只做**裸 TCP / TLS**，
**不支持 WebSocket**。而平台签发的 `brokerUrl` 是 `wss://...`（实测两次都是），
也就是说**按平台给的连接信息，固件现在的 MQTT 库根本连不上**。所以：

- 走 WSS(443) = 要自己实现 WS 客户端 + MQTT 帧，等于重写 MQTT 层 → 不现实；
- 走 8883 = 平台侧必须修好/开放；
- 走 stunnel = Air780EP 上跑不了（文档给 PC 网关的兜底方案，不适用）。

→ **第一件事：确认 8883 到底能不能用。** 两种可能都要问清楚：
(a) 8883 只是本机网络被封 → 换热点复测，通了设备侧就只是 `ssl=true` + 换端口；
(b) 8883 本来就没开 → 要么平台开，要么设备侧必须做 WS，成本差一个量级。

另外确认：**8883 上能不能用同一套候选凭证**（`gwc_...` / 32 位 secret）？
票据只给了 WSS 地址，但账号体系可能是同一个 broker。

### 1.9 真机实测（2026-12-03）：1883 明文可用，8883 不通

新盒子（同款 Air780EP，卡正常）烧最小探针（`tools/portprobe_main.lua`，凭证取自
`.local/pair_*.json`）直连平台 broker：

| 目标 | 结果 |
|---|---|
| `dz.voltkun.com:1883` 明文，新凭证 `gwc_VL20061117001_v1` | **CONACK_OK，约 0.1s** |
| `dz.voltkun.com:8883` 裸 TLS | 18s 后 `ERROR connect`（TCP -13），TLS 没起来 |

结论：

1. **设备端今天就能连平台**：host=`dz.voltkun.com`、port=**1883**、ssl=**false**，
   用户名/密码用绑定凭证（`vb_bind`）。不需要 WSS，也不需要 8883。
2. §9 的问题 1/2 关闭：8883 不是“本机网络被封”，是平台侧没开/不可达；但已经
   不影响交付，1883 可用。
3. 代价：1883 是**明文**，凭证和数据在 4G 链路上不加密。上线前仍建议向平台要
   8883/TLS；设备侧只需换 `port`/`ssl` 两个常量。

---

## 2. topic 对照表

| 用途 | 现在 | 新协议 |
|---|---|---|
| 自述/报到 | `/sys/thing/gw/config/hello/{sn}` | **删除**，改 `config.report` |
| 拉配置 | `/sys/thing/gw/config/get/{sn}` | **删除**，配置由 `config.apply` 下发 |
| 应用回执 | `/sys/thing/gw/config/reply/{sn}` | `$vkbox/v1/b/{bindingId}/c/{ver}/result` |
| 拓扑/子设备 | `/sys/thing/gw/info/post/{sn}` | `.../request` 的 `node.register` |
| 数据上报 | `/sys/thing/node/property/post/{sn}-{n}` | `$vkbox/v1/b/{bindingId}/c/{ver}/telemetry/{nodeKey}` |
| 网关资源 | `/sys/thing/gw/property/post/{sn}` | 同上，`nodeKey="gateway"` |
| 指令下行 | `/sys/thing/gw/service/invoke/{sn}` | `.../command` |
| 指令回执 | `/sys/thing/gw/function/post/{sn}` | `.../result` |
| 属性设置 | `/sys/thing/gw/property/set/{sn}` | 并入 `.../command`（待平台确认） |
| 属性读取 | `/sys/thing/gw/property/get/{sn}` | 并入 `.../command`（待平台确认） |
| 配对临时连接 | 无 | `$vkbox/v1/pair/{ticketId}/{exchangeId}/request|reply` |

---

## 3. 报文信封（所有请求统一）

```json
{"protocolVersion":1,"requestId":"rq-xxx","bindingId":"b-xxx",
 "credentialVersion":1,"operation":"<op>","issuedAt":<unix秒>,
 "expiresAt":<unix秒>,"payload":{...}}
```

- `requestId` 要能对上回包（现在固件没有这个机制，要新增生成器 + 待回表）；
- `issuedAt/expiresAt` 是**秒**，不是毫秒（遥测的 `sampledAt` 才是毫秒）；
- 建议单独一个 `iot/vkmsg.lua` 拼装，别在 iot.lua 里散着写。

---

## 4. 新增持久化（ds_pair，约 400B）

```lua
{
  exchangeId      = "...",   -- 首次生成后永不变（重启/断网复用）
  ticketId        = "...",   -- claim 拿到的
  ticketSecret    = "...",   -- 32 位一次性
  brokerUrl       = "wss://dz.voltkun.com/mqtt",
  bindingId       = "b-cand-9f01",
  credentialVersion = 1,
  clientId        = "vkbox-b-cand-9f01-c1",
  username        = "gwc_VKBOX-DEMO-001_v1",
  secret          = "...",   -- 候选密码，activate 后长期使用
  expiresAt       = 1793600900,
  state           = "paired", -- none/ticket/prepared/active
}
```

- 现固件的 MQTT 凭证是用户填的 `user/pass`（`mqttcfg`），新协议是**平台签发**的，
  两者要并存：手动档继续用用户填的，自动档用 ds_pair；
- ⚠️ 这一份必须能扛住 LFS 自动格式化（见 project-status 6.2）。丢了就是重新配对，
  现场没人会操作。

---

## 5. 改动点清单（按文件）

| 文件 | 改动 | 量级 |
|---|---|---|
| `core/config.lua` | 新增 `VK_*` topic/超时常量；旧 `PLATFORM_*` 保留与否看兼容性 | 中 |
| `iot/pair.lua`（新） | 配对状态机：claim → prepare → activate → config.report；重试/幂等/落盘 | 大（~400 行） |
| `iot/vkmsg.lua`（新） | 信封拼装/解析、requestId 生成、待回表 | 中（~150 行） |
| `iot/iot.lua` | `try_connect` 用 ds_pair 凭证；`build_subs` 换 response/command；删 hello/pull_step 握手；U4→telemetry；U2→node.register | 大（~500 行改） |
| `iot/topo.lua` | 字段名换新协议（nodeKey/endpoint/model.properties[].modbus…），复用现有"一次成串"写法 | 中 |
| `iot/pullcfg.lua` | `config.apply` 的 `configSnapshot` 结构变了（commInterfaces/tsl/devices） | 中 |
| `svc/cmd.lua` | `R:IOT`/`R:MQTT` 加 pair 状态；新增 `W:PAIR` / `R:PAIR` | 小 |
| `frontend` | 配对向导（领票/粘贴票据/配对进度），或"带外交付"页面 | 大（产品决策） |
| 依赖 | HTTPS 客户端（claim）、SHA256（revision） | **待实测固件里有没有** |

---

## 6. 内存预算（这是最硬的约束）

| 动作 | 实测报文 | 连续块需求（估） | 现在余量 | 判定 |
|---|---|---|---|---|
| `node.register`（60 点，精简） | **8412B** | 8.4KB 串 + ~8KB 临时 ≈ **16KB** | 17K | ⚠️ 卡在临界 |
| `node.register`（60 点，完整） | **15372B** | ~15KB + ~15KB ≈ **30KB** | 17K | ❌ |
| `telemetry`（60 item） | **4128B** | 4.1KB + ~4KB ≈ **8KB** | 17K | ✅ 可行（每 5s 一次，要控碎片） |
| TLS 握手（`ssl=true`） | — | 未知，估 +10~20KB 峰值 | 17K | ❌ 待实测 |
| WSS 客户端 | — | Lua 自实现，常驻 + 每帧缓冲 | 17K | ❌ 不现实 |

对比现有 R:VAL（60 行，~11-12KB 临时）已经只剩 3-5K 余量 —— 新协议每一步都比它大。

**结论：瘦身必须排在协议改造之前。** 目标余量 ≥ 35K（manual+60+MQTT），
这样 8.4KB 的 node.register 才有 2 倍以上安全系数。

---

## 7. 三档差异怎么落

新协议里**没有 `onboardingMode` 字段**，三档要落到 `node.register` 的：

```json
"source": "manual|sniff|platform",
"owner": "local|platform",
"acquisition": "active|passive"
```

| 档 | 建议取值 | 说明 |
|---|---|---|
| manual | `source=manual, owner=local, acquisition=active` | 本地手配表，主动轮询 |
| platform | `source=platform, owner=platform, acquisition=active` | 配置由 `config.apply` 下发 |
| sniff | `source=sniff, owner=local, acquisition=passive` | 旁听推断，不主动发请求 |

⚠️ 这三个字段的合法取值**文档没写全**，必须找平台确认（见第 9 节问题 5）。

---

## 8. 重试 / 超时 / 幂等

| 项 | 规则 | 现固件 |
|---|---|---|
| exchangeId | 落盘后**永不更换**，重启/断网复用 | 无 |
| prepare/activate `expiresAt` | `issuedAt + 300s` | 无 |
| 票据有效期 | 15 分钟（手工票据） | 无 |
| claim 失败码 | `GATEWAY_NOT_REGISTERED` / `ALREADY_PAIRED` / `PAIRING_DISABLED` | 无 |
| 正式连接 | `cleanSession=false` | 现在 `clean=true` |
| telemetry | QoS1，无回复，只发 `quality=good` | U4 QoS1，无回复 |
| config.apply | **必须**回 `result`，失败回 `partially_applied`/`failed` | U6 回执 |
| credential.renew | 到期前 7 天内，幂等 | 无 |

---

## 9. 必须找平台确认的 6 个问题（可直接复制）

1. ~~**8883 是否已开放？**~~ **已实测（12-03，真机 4G）**：8883 不可达（TCP -13）；
   **1883 明文可用**，新凭证 CONACK_OK。设备侧改用 1883，此问题关闭。
2. ~~**能否只用 8883（不用 WSS）？**~~ **已绕过**：设备直接用 1883 明文，
   不需要 WSS 或 8883。安全上仍建议平台后续开 8883/TLS。
3. ~~claim 端点返回 500~~ **已解决**：SN 备案后 claim 正常返回票据（12-02 实测）。
   （未备案的 SN 仍回 500「系统繁忙」而不是 `GATEWAY_NOT_REGISTERED`，属于错误码不规范，可选反馈。）
4. ~~`node.register` 单节点 property 上限~~ **已测**：60 个 property 一条报文可以
   （完整 15.4KB / 精简 8.4KB 都被接受）。改成问：
   **`prepare` 返回 `CANDIDATE_EXISTS` 后，有没有"取消候选"的 operation？**
   设备断电重启后如果丢了候选凭证，现在只能等 ~30 分钟自然过期。
5. **sniff 档怎么表达？** `source/owner/acquisition` 的合法取值表是什么？
6. **老协议还支持吗？** 现网已部署设备用的是 `/sys/thing/gw/...` + hello。
   `$vkbox/v1` 是只对新设备，还是所有设备都要迁？`topic_format='v3'` 和 `unified` 什么关系？

---

## 10. 建议实施顺序

1. **平台确认 8883**（阻塞，零代码成本）
2. **瘦身**：把 manual+60 的余量从 17K 抬到 35K+（见 `docs/project-status.md` 任务 2）
3. 新增 `ds_pair` + `iot/vkmsg.lua` + `iot/pair.lua`（只做配对，不动数据面）
4. `node.register` + `telemetry` 数据面
5. `config.apply` 下行
6. 前端配对向导

粗估：新增 ~800–1200 行 Lua，改 ~600 行，**在瘦身完成前不建议开工**。

---

## 11. 体积账本（2026-12-03，真机校准）

先说结论：**脚本区不是瓶颈，Lua 堆才是。**

LuaTools 数的是【编译后的脚本数据】，不是源码字节。同一份 prod 快照实测：

| 烧录选项 | 工具报“已使用” | Lua 堆空闲（idle） | 结果 |
|---|---|---|---|
| 无调试信息 | **174KB / 256KB** | ~31.6K（GC 后 34K） | 正常，前端命令全部能读 |
| 仅变量名 | 225KB（+51K） | ~12.1K | 分配失败（`alloc 80` 都失败），R:ID 超时 |
| 仅行号 | 268KB | — | 合并失败（>256KB），烧不进 |

结论：

- **只能选「无调试信息」**。调试信息不只吃脚本区，还吃 Lua 堆：变量名让 idle
  空闲从 31.6K 掉到 12.1K，60 点场景直接没有分配余量。
- 源码 244K 的那份快照，工具只报 174K —— 源码口径是**保守上界**（系数 ~0.71）。
  `prep_burn.ps1` 现在两个数都打，判超用 `上界 × 0.75`。
- 所以之前“余量 11K、必须砍功能”的判断是错的。脚本区真实余量 ~80K，
  `bus/mon.lua` 不需要从 prod 里排除（它本来就不进 manual 的堆）。

`prep_burn.ps1` 的档位（只影响烧录快照，仓库文件不删）：

| 档 | 输出目录 | 排除 | 源码上界 | 估算编译 |
|---|---|---|---|---|
| `-Profile dev`（默认） | `build/lua_burn` | 无 | 269K | ~202K |
| `-Profile prod` | `build/lua_burn_prod` | `lbsLoc2.lua`(4K) | 266K | ~200K |

| 文件 | 源码口径 | 说明 |
|---|---|---|
| `iot/iot.lua` | 57K | 老协议全在里面（hello/pull/topo/U4），按"只做新协议"重写后可省 ~25K |
| `svc/cmd.lua` | 43K | R: 命令层，前端在用，不动 |
| `bus/mon.lua` | 24K | 嗅探，惰性加载，不进 manual/platform 的堆 |
| `cfg.lua` | 23K | 配置/紧凑行/分片，核心 |
| `iot/vkboxlite.lua` | 12K | **新增**：$vkbox/v1 编解码（纯函数） |

真正的减法只有堆（307192 池，idle 已用 ~273K）。LuatOS 在 require 时把字节码装进
Lua 堆，所以**脚本省 1K ≈ 堆省 1K**（`test_codesize.lua` 量过：谁先 require 谁付全款）。
砍脚本的唯一理由是为了省堆，不是为了 256K。

### 11.1 已完成：`firmware/iot/vkboxlite.lua`（编解码，纯函数）

| 能力 | 函数 | 备注 |
|---|---|---|
| 解析 config.apply | `parse_config_apply(body)` | **不 json.decode**：`find_array` + 逐对象迭代，一次只持有 ~200B |
| 两种形状 | 节点级 `tsl.properties[]` / 网关级 `deviceTSL[]` | 字段别名都认（portName/serialPort、N/none） |
| 折成轮询配置 | `to_poll(p, base)` | 直接给 `cfg.normalize_poll` 吃 |
| 信封 | `envelope(op, ctx, payload)` | issuedAt/expiresAt 秒 |
| config.report | `payload_config_report` | |
| node.register | `payload_node_register` | 60 点实测 8.4KB 量级 |
| telemetry | `telemetry(ctx, nodeKey, items)` | 没有 operation/requestId 的独立帧 |
| 回执 | `result(ctx, r)` | appliedVersion/actualRevision |
| topic | `topic(bindingId, ver, kind, extra)` | |
| revision | `revision(rows)` | 5.1/5.3 都能跑的乘加哈希（不用 `~`） |

单测 `tests/lua/test_vkboxlite.lua` 直接用真报文
`docs/samples/config-apply-node60.json`（11042B）断言：60 行、地址 0..59、
uint16、串口 9600/8/1/N、设备 addr=1、targetVersion=1/baseRevision=12/takeover=true，
以及两种形状兼容。全仓 Lua 用例 **32/32 PASS**。

### 11.2 已完成：`firmware/iot/vkboxlite_link.lua`（接入层）

| 能力 | 接口 | 说明 |
|---|---|---|
| 绑定凭据 | `set_binding/load_binding/clear_binding` | fskv 键 `vb_bind`，k=v 文本不是 JSON；密码里的 `=` 原样保留 |
| 会话 | `start/stop/kick` | `cleanSession=false`，只订 `.../command` 一个 topic |
| 下行分发 | `on_frame(topic, payload)` | 返回 `(out_topic, out_payload, action)`；action = apply/dup/report/invalid/topic |
| 回执 | `result` | appliedVersion=targetVersion，actualRevision=落盘后版本 |
| 幂等 | `last_apply_id` | QoS1 重投同一个 requestId 不再落第二遍盘 |
| 上行 | `publish_telemetry` / `publish_node_register` | QoS1 |
| 状态 | `status()` | paired/connected/subscribed/rx/tx/applied/failed/last_err |

内存策略（跟 `W:CBEGIN` 保存大配置同一条思路）：
`config.apply` 到达 → 先 **销毁 MQTT client**（实测 `mqtt.create` 常驻 ~20.5KB）→ GC →
再调注入的 `on_apply` 落盘 → 回执塞 `pending_result`，**回连后第一件事补发**。
平台看到的是掉线 1~3 秒；重投由 `last_apply_id` 挡住。

落地钩子（下一步接进 iot.lua）：
```lua
link.on_apply = function(parsed)   -- 由 iot.lua 注入
    -- 1) ctrl 切 platform 档（写 ds_pull 槽）
    -- 2) poll.stop() + 两轮 GC 腾内存
    -- 3) cmd.commit_config(vkbox.to_poll(parsed, 当前配置))   ← 已导出
    -- 4) 返回 true, nil, 新 revision
end
```

`tests/lua/test_vkboxlite_link.lua` 覆盖：凭据往返、真报文 apply、幂等、失败回执、
config.get、telemetry/node.register 的 topic+QoS。全仓 Lua 用例 **33/33 PASS**。

### 11.3 iot.lua 的老协议（脚本区最大的一块）—— **已删干净（12-03 晚）**

外部对 iot 的调用面（改完必须保持）：
`init / start / status / kick / hold / report_now / apply_cfg / pull_start /
pull_status / pulling / hello / reply_config / set_manual`（main / ctrl / cmd 三处）。

| 老接口 | 新语义 |
|---|---|
| `hello()` | platform 档 → `node.register` + `config.report`；manual 档 → 老 U1 hello 原样保留 |
| `pull_start()` | platform 档 → 请求一次 `config.report`（平台自行决定是否下发 apply）；别的档 → 不连平台 |
| `report_now()` | platform 档 → 立即上发一轮 telemetry；manual 档 → 立即发一轮 U4 |
| `apply_cfg()` | 手动档的 W:MQTT 通路原样保留（存的是用户自己的 broker） |
| `hold(on)` | 暂停/恢复上行（大保存窗口用） |

**platform 连接参数（12-03 真机确认）**：`dz.voltkun.com:1883`、`ssl=false`，
用户名/密码用 `vb_bind`（`gwc_...` + 32 位 secret）。8883/WSS 不用。

#### 删掉了什么（iot.lua 3249 行 → 1942 行）

| 删掉的东西 | 为什么能删 |
|---|---|
| `build_topo` / `topo_sig` / `send_topo` / `prop_id_name` | 老平台的 U2 拓扑帧（带 nodes）。新协议没有这一帧 —— 节点清单由 `node.register` 带 |
| `iot/topo.lua`（模块） | 只被上面那几个用 |
| `pull_step` / `pull_finish` / `auto_apply` / `recv_push` / `handle_downlink` / `downlink_write` / `claim_ok` / `func_reply` / `node_invoke_topics` | 老平台的配置拉取 + 下行（config/get、service/invoke、property/set、property/get） |
| `iot/pullcfg.lua`（模块） | 只被上面那几个用 |
| `build_subs()` 里那 5 条平台 topic | 新凭证的 ACL 只放行 `$vkbox/v1/...`；订老 topic 会被 broker 断连（1005） |
| `should_pub_platform()` / `should_pub_topo()` | 只管老平台的 U1/U2/U3/U5/U6/U7 闸门 |

**手动档保留了什么**：`publish()`（U4）、`send_meta()`（U2 meta）、
`send_gw_res()`（U3 资源 + U5 阈值告警）、`send_hello()`（进 manual 档发一次）、
MQTT 连接/订阅（只订用户自己的 `sub_topic`）、`build_items` 的别名映射。
U4 的 ack 过滤只对 sniff 生效，manual 不受影响。

#### 2026-12-04：老平台消息集(U1~U7 / D1~D4)的常量也摘了

平台侧确认「以前那个 U1~U7 和 D1~D4 暂时用不了」。那批**消息本体**
（hello / config-get / service-invoke / property-set / property-get /
U4~U7 的上行）上一轮已经从 `iot.lua` 删干净了；这一轮把**剩下的常量与
显示表**也摘掉，免得"代码没了、常量还在"，下次谁照着常量又写一遍。

设备侧 `firmware/core/config.lua` 删掉：

| 删掉的常量 | 为什么能删 |
|---|---|
| `PLATFORM_GET_TOPIC` / `PLATFORM_REPLY_TOPIC` / `PLATFORM_PUB_TOPIC` / `PLATFORM_FPOST_TOPIC` / `PLATFORM_FUNC_TOPIC` / `PLATFORM_FUNC_NODE_TOPIC` / `PLATFORM_PSET_TOPIC` / `PLATFORM_PGET_TOPIC` | 老协议专用，全仓库零引用（D1/D2/D3/D4 的下行 + U4/U6/U7 的上行） |
| `PULL_DTYPE` / `PULL_ORDER_OK` / `PULL_PARITY` | 老 `dataType`/字节序/parity 映射；现役的那份在 `iot/vkboxlite.lua`（`DT2MB` / `MB2DT` / `PARITY`） |
| `PULL_TIMEOUT_MS` / `PULL_CONNECT_MS` | 老拉取状态机的两个超时 |
| `HELLO_RE_S` / `HELLO_BACKOFF_S` | 老 U1 hello 的重发节奏 |

**保留**（手动档还在用，和 platform 不是同一套逻辑）：`PLATFORM_VENDOR` /
`PLATFORM_MODEL` / `PLATFORM_HELLO_TOPIC` / `PLATFORM_INFO_TOPIC` /
`PLATFORM_RES_TOPIC` / `PLATFORM_EVENT_TOPIC`。

前端同批摘掉：`renderer/topics.js` 只剩手动档的 `PLATFORM_HELLO_TOPIC` +
`PLATFORM_INFO_TOPIC`；`platformExtraTopics()`（10 条老 topic）与
`sniffExtraTopics()`（D2/D2n）**整个函数删掉** —— 留着前端就会继续显示
一堆平台根本不听的地址。平台档的真 topic 改为由设备 `R:BIND` 报回
（`topics = {cmd,result,tele,request}`），前端「平台绑定」面板显示。

设备侧 `iot/mqttcfg.lua` 的 `profile()` 自动档分支不再编老地址
（`pub/sub = nil`、`pub_topics = {}`）—— 原来它返回的是
`/sys/thing/node/property/post/{sn}-1`，平台档根本不订那条。

#### 量到的省了多少（仿真器 64 位，dev 快照）

| 口径 | 删之前 | 删之后 | 差 |
|---|---|---|---|
| `iot/iot` 一个模块 | 106.3 KB | **75.1 KB** | **-31.2 KB** |
| 全仓我们自己的代码 | 477.1 KB | **432.5 KB** | **-44.6 KB**（含删掉的 topo/pullcfg 两个模块） |
| 红线余量（红线 480 KB） | 2.9 KB | **47.5 KB** | +44.6 KB |

prod 快照的脚本区（`prep_burn.ps1` 口径）：

| 口径 | 删之前 | 删之后 |
|---|---|---|
| 源码 | 618.9 KB | **535.3 KB** |
| 去注释后 | 259.8 KB | **228.1 KB** |
| 估算编译值 | 205.5 KB | **180 KB** |

脚本省 1K ≈ 堆省 1K（LuatOS 在 require 时把字节码装进 Lua 堆），
所以这 -31K 模块体积在设备上大约等于 **-25K 堆余量**。

#### 顺手修掉的两个真 bug

1. **`SHARED_BUF` 作用域**：`local SHARED_BUF` 声明在 `build_items` **之后**，
   Lua 的 local 从声明那行往后才可见 → `build_items` 里解析成**全局**
   `SHARED_BUF`（nil）→ `attempt to index a nil value (global 'SHARED_BUF')`。
   `publish()` 有 pcall 兜着，**现场表现只是"U4 不发了"**（日志里
   `build_items failed`），根本看不出是作用域问题 —— 靠 `luac -l -l` 看到
   `GETGLOBAL SHARED_BUF` 才定位到。现在块挪到 `build_items` 之前。
2. **`R:STAT` 的 `pub` 键重名**：表构造子里 `pub` 出现两次（一次是"生效发布
   topic"，一次是"上报调度状态"），Lua **后者覆盖前者** → `s.pub` 变成一张调度表，
   前端 `mqtt.js` 的 `(s.pub ? [s.pub] : [])` 兜底就把表当 topic 显示。
   调度那个改成 `pub_sched`。

> 教训：改完固件用 `luac -l -l firmware/iot/iot.lua` 扫一遍 `GETGLOBAL`，
> 跟改之前的列表做差 —— **多出来的全局名就是"删掉的 local 还有调用点"**，
> 这是 Lua 里最容易漏的一类错（编译不报错，运行才炸）。

---

## 12. 固件侧落地现状（2026-12-03，`2adb140` / `9a872bf`）

### 12.1 iot.lua 改成【双通道】

`iot.start()` 现在只起**一个**协程 `lane_loop`，按 `lane()` 分流：

| lane | 判据 | 跑什么 |
|---|---|---|
| `platform` | `ctrl.get_mode()` = platform（或 `S.plat_pending`） | `iot/vkboxlite_link.lua` 会话 + `platform_tick()` 按 `interval_s` 发 telemetry |
| `manual` | `set_manual(true,"manual")` 写的 hint，或 mode=manual 且 `mqttcfg.manual_on` | 老 `task_main`（U4 → 用户自己的 broker） |
| `off` | idle / sniff | 不连任何 broker（老平台协议已退役） |

切档 1 秒内生效（`lane_loop` 每轮重新判 `lane()`）。`S.lane_hint` 只在
`manual` 时写 —— 因为 **sniff 档也调 `set_manual(false)`**，只看 bool 分不清
"要去平台"还是"只是把手动订阅清掉"。所以 `set_manual` 改成 `set_manual(on, mode)`，
`mode` 由 `ctrl.switch_mode` 显式传（`ctrl.lua` 两处调用都改了）。

### 12.2 凭证两套分开（这是本次最要紧的行为变化）

- platform 档的连接参数**只**来自 fskv 的 `vb_bind`（`W:BIND` 写入），
  不再读 `mqttcfg`；
- `set_manual` **不再写 mqttcfg** —— 老实现切 platform 时会把 host/port 重置成
  平台默认值、`mqttcfg.normalize` 又清掉手动档的 `user/pass`，
  切回 manual 用户的 broker 就没了。现在两套凭证互不覆盖；
- `W:MQTT`（手动档用户自己的 broker）通路**原样保留**。

### 12.3 绑定：`W:BIND` / `R:BIND`

| 命令 | 作用 |
|---|---|
| `W:BIND={json}` | 写绑定凭据（host/port/ssl/clientId/username/password/bindingId/nodeKey/credVer/nodeSn/slave）。设备端 `set_binding` 兼容 `pair_*.json` 的字段名（`secret`→password、`credentialVersion`→credVer、`url`→host，端口缺省 1883） |
| `R:BIND` | 读绑定/会话状态（**不含 secret**） |

入口有两条：

- 前端 platform 档 → MQTT 子页 →「平台绑定」面板（粘 `pair_*.json` 全文 →
  「写入绑定」）；新增 `frontend/tests/test_39_bind_platform.js`；
- `tools/bind_probe.js`（命令行版）：`node tools/bind_probe.js --port COM12`，
  读完 `.local/pair_<SN>.json` 自己拼 `W:BIND` + `W:MODE=platform`。
  ⚠️ 它**不写** `W:BOOTMODE` —— 那条命令会把另一档的配置清掉。

### 12.4 `config.apply` 落地链

```
平台 config.apply → vkboxlite_link.on_frame → 销毁 MQTT client → GC
  → iot 的 platform_on_apply(parsed)
      ├ poll.stop() + 两轮 GC
      ├ vkboxlite.to_poll(parsed, 当前 ds_pull)
      └ cmd.commit_config(poll 表)   ← 复用 W:CFG 同一条落盘路径（写 ds_pull + 起 poll）
  → 回执 result（appliedVersion=targetVersion, actualRevision=baseRevision）
  → 重连后补发 result + config.report
```

`actualRevision` 取下发包里的 `baseRevision`（探针实测平台认这个数），
不是内容哈希。

### 12.5 单测

- Lua **32/32 PASS**（删掉 `test_topo.lua` —— 它测的是已经退役的 `iot/topo`；
  新增：`to_poll` + `normalize_poll` 吃 60 点真报文、
  `set_binding` 的 `url/secret/credentialVersion` 别名）；
- 前端 **61/61 PASS**（新增 `test_39_bind_platform.js`；
  `test_sniff4_alias_edit.js` / `test_34_empty_poll.js` 里断言老协议结构的
  两条改成断言新结构）。

---

## 13. 还没做完的（按优先级）

1. **真机没验过 platform 链路**：`W:BIND` → 连接 → 平台下发 60 点 → 回执，
   这条链第一次跑是在这一版。烧 prod（无调试信息），先看 `R:STAT` 的堆余量，
   再看 `R:BIND` 的 `connected`。
2. **平台 `generation` 回执**：平台 `config-sync` 仍 `pending_remote /
   lastAckedGeneration=0`。`config.apply` 里没有 `generation` 字段，
   `result` 里我们只回 `appliedVersion/actualRevision`。要问平台：代次从哪走。
3. **网关级物模型/上报服务还是空的**（`/devcom/gateway/config/2027` ③物模型
   ④上报服务未配置），只有节点级点表。
4. **sniff 档现在不连平台**（老协议退役，没有等价协议）。以后要做
   "sniff 推断 → node.register"，在 `platform_tick` 里加一条即可。
5. **手动档的 hello/meta/gw_res 还发老 topic**（`/sys/thing/...`）。用户自己的
   broker 上没人订这些 topic，等于白发三帧。如果用户的手动 broker 恰好就是
   dz.voltkun.com，会被新 ACL 断连（1005）—— 这种配置要跟用户说清楚。



---

## 14. 真机跑通记录 + 内存真相（2026-12-04）

### 14.1 设备身份：SN 换了，配对要重做

新盒子的 SN 是 **`VL20261012001`**（旧盒是 `VL20061117001`），IMEI
`869080075432437`。平台签发的凭据**按 SN 绑定**（`username=gwc_<SN>_v3`），
所以旧的那份凭证在新盒上不能用 —— 重新配对：

```
node tools\pair_probe.js --sn VL20261012001 --pair-only
```

产出 `.local/pair_VL20261012001.json`：

| 字段 | 值 |
|---|---|
| bindingId | `84a53bf4-727d-4561-a305-2cf3ee792da7` |
| credentialVersion | 3 |
| clientId | `vkbox-84a53bf4-727d-4561-a305-2cf3ee792da7-c3` |
| username | `gwc_VL20261012001_v3` |
| secret | 32 位 |
| gatewayAssetId | 5 |

写进设备：`node tools\bind_probe.js --port COM4 --sn VL20261012001`
（绑定存在 fskv 的 `vb_bind`，**重烧固件不会丢**）。

### 14.2 结论先行：瓶颈不是"总量"，是**最大连续块**

真机 `R:MEM` 的读数（`lua:used/total` + `max:`）：

| 状态 | 池用量 | 空闲 | 最大连续块 |
|---|---|---|---|
| idle（无 SN 未起） | 260920/307192 | 46K | **6~12K** |
| manual 档（60 点已配） | 284416/307192 | 22K | 6K |
| platform 档（连上平台后） | 296280/307192 | **11K** | **3K** |

**LuatOS 的分配器不合并相邻空闲块**（老注释里早就写过，这次又验证了一遍），
所以"还有 46K 空闲"不代表"能申请到 46K"。真正决定生死的是**最大连续块**：

- `mqtt.create` 要一次拿到 ~15KB 连续 → platform 档只剩 3K 时**申请失败**
  → `E/mem memory allocation failed` → **Lua VM 退出 → 设备重启**。
  现场症状：切 platform 档回 `RET:MODE=OK`，然后控制台彻底没应答，
  几十秒后设备重启回 idle。
- 同样内存下切 manual 档没事（max 6K 时 client 能建起来）。

### 14.3 三处改动（都是为了把"尾巴"腾出来）

| 改动 | 效果 |
|---|---|
| **手动档拆到 `iot/manual.lua`（惰性加载）** | `iot/iot` 74.0 → **34.4 KB**（仿真器字节码）。platform 档不再背手动档那 ~25KB |
| **platform 档空槽时不提前加载 `bus/poll`** | 少 17KB 常驻；以前提前背它，最大连续块从 6K 压到 3K，正好是 mqtt.create 失败的那一刀 |
| **`R:MEM` 的最大块探测每档探完立刻回收** | 以前那串 1K~16K 一直活着，量的是"我自己占着"的假数字，函数返回后还留一堆空洞 —— 现场表现是"查一次内存，设备反而更容易崩" |

### 14.5 2026-12-04 下午：60 点落盘还是 OOM，根因是**落盘那一刻现拉 69KB 命令层**

烧 `2026-12-04-vkbox-v2`（HEAD `60b3960`）后的真机读数（platform 档、
连上平台、`R:MEM`）：

```
RET:MEM=mode:platform lua:221K lua:280376/307192 sys:97/198K max:6144 fail:8192
```

- 池 **307192**，已用 **280376**，空闲只有 **26816**
- **最大连续块 6144**（比上一版还小）
- `W:APPLYTEST=60` → `RET:FAIL:handler error:not enough memory for buffer allocation`
  （连 11KB 的报文都拼不出来；日志里 `E/mem ... alloc 1024`）

#### 根因不是"总量不够"，是**峰值那一刻多了一个 69KB 的模块**

`iot.on_apply` 落盘那一步是 `pcall(require "svc/cmd")` 再取 `commit_config`
—— **在最缺内存的一秒，现拉 69KB 的命令层进来**。60 点落盘本身要
11KB 报文 + 12KB 点表 + 5KB JSON（≈28KB 连续），加上这 69KB 必死。

#### 三处改动

| 改动 | 说明 |
|---|---|
| **新建 `firmware/svc/apply.lua`** | 「归一化 → 落盘 → 重启轮询 → 平台回报」整条从 `svc/cmd.lua` 原样搬出来（连同 trc 采样和 `bus/poll` 的惰性加载）。`cmd.lua` 仍然 `require` 它（W:CFG / W:CFINISH 走同一条路，**绝不另写一份**）；`iot.on_apply` 直接 `require "svc/apply"`，只多几 KB |
| **`svc/cmd` 改成按需加载** | `main.lua` 不再开机就 require 它；第一条控制台指令到达时才加载（`load_cmd()`）。现场没人接控制台 → 命令层一次都不加载。`R:BOOT` / `W:APPLYTEST` 留在加载器里就地应答 |
| **`cmd.lua` 不再覆盖 `_G.vcom_handle`** | 覆盖了 main 的加载器就是死循环：首次加载 cmd 时钩子被换成 `M.handle`，而 `init()` 还没跑，第一条指令撞空表 |

**为什么 `W:APPLYTEST` 要留在加载器里**：它要验的正是"现场没人接控制台
时"平台下发放不放得下。走 `svc/cmd` 就会先压 69KB 进来，测出来必然偏悲观
甚至假失败。

**这一版的代价**（要记住）：platform 档下命令层只剩 ~96KB 空闲，而加载
`svc/cmd`（44KB 源码）本身要一次申请大块 —— **能不能加载成功要真机验**
（`R:STAT` 一条就够，验完就知道）。若加载不了，就得把命令层再拆细
（把 `W:CFG`/`W:CBEGIN`…/`reg_debug_cmds` 做成惰性 `svc/cmd_extra.lua`）。

### 14.7 预留块：11KB 报文进不来的真正解法（2026-12-04 晚）

`2026-12-04-vkbox-v3` 的真机读数（platform 档、命令层未加载）：

```
E/mem memory allocation failed total 307192, used 261256, alloc 10308
```

| 口径 | 数值 |
|---|---|
| 池 | 307192 |
| 已用 | 261256（命令层改成按需加载后，比 v2 少 19K） |
| 空闲 | **45936** |
| 最大连续块 | **< 10308**（连 10.3KB 的报文都申请不到） |

**关键**：空闲 46KB，但最大连续块不到 10KB —— LuatOS 的分配器**不合并相邻
空闲块**。所以「总量够」不等于「拿得到」。

#### 两条改动

| 改动 | 做什么 |
|---|---|
| **预留块**（`iot/vkboxlite_link.lua`） | 开机时（池子还干净，能拿到连续大块）先**占住** 20KB；连上平台且空闲时**放掉** —— 放掉那一刻池里就有了一块确定的大空间，平台推下来的 11KB 报文进得来。放着不管就一直被占着，所以要挑时机放；放掉之后不再占回来（下行随时会来） |
| **platform 档提前加载 `bus/poll`**（`bus/ctrl.lua`） | 只加载模块、**不起轮询**。落盘那一刻已经没有空间再编译一个 17KB 的模块（poll+mbus 的源码串 + 字节码要连续 30KB+）。开机时加载只是把峰值从「落盘那一刻」挪到「开机那一刻」——源码串加载完就还掉，变成一块可复用的连续空间 |

> 2026-12-03 那次「platform 档别提前加载 poll」的理由是**当时命令层常驻**，
> 池子只剩 3K 连续块、`mqtt.create` 直接失败。现在命令层改成按需加载，
> 前提变了，所以结论也反过来了。

#### 现场怎么量

`svc/probe.lua`（新）：**不加载 `svc/cmd`** 的轻量诊断 —— 因为 platform 档
的池子本来紧，命令层一进来就量不出「还剩多少连续空间」了。

| 指令 | 作用 |
|---|---|
| `R:MEM` | 与 `svc/cmd.lua` 的 `R:MEM` 同格式：`mode:` / `lua:221K` / `lua:280376/307192` / `sys:97/198K` / `max:6144 fail:8192` |
| `W:RESERVE=<n>` | 占/放预留块（实验用） |

> ⚠️ `R:MEM` 有副作用：试分配成功后立刻回收，但那块空间会变成池里的一个
> 空洞，后面的大块申请可能就借着它成功了 —— 「查一次内存设备反而变好」
> 不是错觉，现场别拿它的数字当「没动过」的基线。

### 14.9 v5/v6 真机结果：**60 点落盘通了**，但「落盘之后再推一次」不行

| 版本 | 落盘前 max | 落盘后 max | W:APPLYTEST=60 | 备注 |
|---|---|---|---|---|
| v4 | 14336 | — | 失败 `alloc 10308` | 预留块 32KB 生效（max 从 2048 涨到 16384），但自检拼两段要 32KB 连续 |
| v5 | 14336 | 10240 | **成功** | 自检改成一次拼包（峰值 10.4KB，与真实链路同量级） |
| v6 | 16384 | 10240 | 成功（第 1 轮）／失败（第 2 轮） | 预留块 40KB + 落盘后放掉配置解码缓存 |

v5/v6 第 1 轮的完整证据（真机日志）：

```
RET:APPLYTEST=OK;60 points, 10987B, action=apply, luaUsed=232960->268784
I/user.poll started(pull), regs=60 slave=1 baud=9600 parity=0 timeout=500ms
I/user.poll Tx s1 fc3 addr=0 qty=60 rows=60 A1+59      ← 60 点合并成一帧读
D/user.poll on_receive id=1 len=125 flag=true
I/user.poll Rx s1 addr=0 qty=60 rows=60 ok               ← 60 点全回来
I/user.poll round 1 ok=1 timeout=0 werr=0
```

#### 「落盘之后再推一次」为什么不行（实测，不是猜）

连测 72 秒（`tools/mem_watch.js`）：**最大连续块稳定在 10240**（空闲在
30~48KB 之间随 GC 波动）。也就是说碎片化是**稳态**，不是"被慢慢吃光"：

- 60 点配置一落盘，池子的**常驻涨 25KB**（poll 的 `lastCfg` + collector 的
  60 个点 + 帧环）→ 空闲只剩 38KB，且全是 ≤10KB 的碎块
- 11KB 的报文需要 **11004 连续** → 差 764 字节
- 更糟：**失败的尝试会毁掉最大的那个洞**（那 60 段 property 的小分配会从
  最大连续块里挖）→ 10240 掉到 8192 → 越试越没戏

#### 顺带暴露的更要紧的问题：命令层会「失联」

`svc/cmd` 的**源码**就 42KB，而那个状态下空闲总共才 30~48KB 且是碎的
→ 命令层**永远加载不进去** → 设备变成"控制台失联"（前端连不上、状态读不到）。

**对策（v6 已做）**：`svc/probe.lua` 扩成能顶替命令层的那几条
（`R:STAT` 同形 mode/data/guard/mqtt、`R:BIND`、`W:CLRPULL`、`R:MEM`、
`W:RESERVE`）—— 它们要用到的模块（ctrl/collector/guard/iot/cfg）本来就常驻，
拼一份状态不额外占什么。`main.lua` 里命令层一旦加载，这些命令仍归命令层管
（它给得更全）。

#### 下一步（要动结构，不是一行开关）

「第二次下发」要过，得让**稳态的最大连续块 > 11KB**。两条路：

1. **把 platform 档的常驻砍掉 30KB**（`cfg.lua` 22.9KB / `iot/iot.lua` 18.6KB
   这两块最肥）—— 空闲从 38KB 涨到 68KB，按碎片比例连续块能到 ~14KB ✔
2. **让预留块在"等下行"的窗口里才放掉**（现在是连上就放、之后每分钟刷新一次，
   池子被运行时吃掉就换一块）—— 治标：碎片化本身还在

### 14.10 验收工具（都能自动化）
| 工具 | 干什么 |
|---|---|
| `tools/port_probe.js` | 扫串口 + 发一条指令看回包（控制台是 **COM4**） |
| `tools/watch_mode.js` | 切档并盯 `R:STAT`（看 uptime/lua_kb/connected） |
| `tools/mem_timeline.js` | 触发一次重启，高频盯 `R:MEM`（看堆怎么从开机到碎掉） |
| `tools/try_platform_fresh.js` | 反复发 `W:MODE=platform`（盯"刚重启完、池子还干净"时能不能进档） |
| `tools/inject_apply.js` | PC 当假平台下发 60 点（见下） |
| `tools/sim_platform.ps1` | 在 LuatOS 仿真器里跑固件的 platform 档（log 打到 stdout；真机 log 走 UART0 物理引脚，USB 看不到） |

**`inject_apply.js` 的坑**：新凭证的 ACL **认死 clientId** —— 用
`vkbox-<bindingId>-c3-pc` 连过去直接 `CONNACK rc=5`（未授权）。所以改成
「用设备的 clientId + 持久会话」：PC 顶掉设备那条连接 → **不订阅**
`.../command` 直接发 → 消息排队在这个持久会话里 → PC 断开 → 设备重连
（同 clientId, cleanSession=false）→ 取走那帧 → 落盘 → 回 result。
设备侧结果看 `R:STAT` 的 `platform_rev` / `platform_applied`。

## 15. 2026-12-07：平台侧根因 + fskv 块预算（v13）

### 15.1 平台为什么不理新盒（决定性对照实验）

现象：新盒（SN `VL20261012001`）`node.register` 发出去，平台**一个字都不记** ——
网关 5 的 `updateTime` 不动、网关日志停在 10-24、连 REJECT 都没有。

对照实验（同一台 PC、同一时刻、只换凭据）：

| 用哪套凭据连 broker | 网关 `updateTime` | 设备 `networkIp` |
|---|---|---|
| 老设备 `.local/pair_VL20061117001.json` | 立刻变成当前时间 | 变成本机 IP |
| 新设备 `.local/pair_VL20261012001.json` | 纹丝不动 | 无 |

根因：网关 5 的 `deviceId=100269` 在 `iot_device` 表里**已不存在**（`GET /prod-api/iot/device/100269`
→ 「设备不存在或无权访问」；网关 5 备注写着「现场设备档案恢复: 重刷库丢失」）。
平台处理 `$vkbox/v1` 帧是「网关 → iot_device」链路，设备行更新失败整帧就被丢掉。

修复（全部在平台后台，设备侧一行没改）：

1. `POST /prod-api/iot/device` 补设备档案 —— **必须带 `productName`**，
   否则 MySQL 报 `Field 'product_name' doesn't have a default value`，
   接口只回一句 `{"code":500,"msg":"系统繁忙"}`（真实原因在
   `GET /prod-api/monitor/operlog/list` 的 `errorMsg` 里）。
   body：`{deviceName, productId:10, productName:"VKBox网关", serialNumber,
   deviceType:2, status:1, transport:"MQTT", firmwareVersion:1, ...}` → `deviceId=102427`。
2. `POST /prod-api/devcom/gateway/unbindDevice?gatewayId=5` 清掉悬空引用
   （先解绑这一步也可以单独做，解完 `deviceId` 变空）。
3. `POST /prod-api/devcom/gateway/bindDevice?gatewayId=5&deviceId=102427`。

做完这三步，设备再连：网关 5 `status=1`（在线）、设备 102427 在线带 IP，
`node.register` 被受理 —— 平台**自动新建产品 190「VKBox网关-VL20261012001-1」**
（60 个点，`createBy=vkbox-pairing`），节点 `nk-1` 落在产品 190 下，
`platformSn=VL20261012001-1`、`unowned=60`。

### 15.2 接管与下发（平台 API 全流程）

```
POST /prod-api/devcom/config-sync/nodes/nk-1/takeover   body {"productId":190}
  → {"takenOver":60,"generation":1,"publish":{"sent":true,
     "message":"已按合同 config.apply 命令发布 (快照内嵌, 非 URL)"}}
POST /prod-api/devcom/config-sync/gateways/5/reconcile   （立即对账）
  → semantic.sent=true, topic=$vkbox/v1/b/<bindingId>/c/3/command
POST /prod-api/devcom/config-sync/nodes/nk-1/release     body {"productId":190}
  → {"released":60,"owner":"gw:5","generation":2}   ← 重新接管前先释放
```

- **takeover 只在「平台还没拥有」时真的发帧**：节点已经是 `owner=platform` 再调
  一次只回 `takenOver:0 / generation:null`，**不发**。要重发必须 `release` → `takeover`。
- `reconcile` 发的不是 `config.apply`，是平台所谓的「**语义覆盖**」（`payloadHash`
  每次相同），设备现在会把它记进 `R:BIND` 的 `last_op / last_op_len / last_op_head`
  并打一条 warn（v13），不再静默 ignore。
- `POST /devcom/gateway/forceConfigSync/{sn}` 只在 `configSyncStatus` 里留一条
  `{"state":"pending","msgId":"hello-…"}`，对 `$vkbox/v1` 这条链路**不发任何帧**。
- 网关级物模型/上报服务仍是空的（`GET /devcom/gateway-config/5` 无 configId）。

### 15.3 设备侧：60 点落盘失败的真正原因 = fskv 大值块

`config.apply` 到了、解析也过了，卡在 `fskv.set`：

```
14:17:48.437 I/mqtt mqtt closing socket ... mqtt_state:3   ← 落盘前按设计销毁 client
14:17:49.520 W/user.cfg fskv.set failed: ds_pull.5 529B false
14:17:49.521 W/user.vkboxlite config.apply failed: 分片5写入失败: fskv.set 拒写(片 529B): false
```

不是内存、不是单值 4096 上限（那一片才 529B），是**大值块预算**：
值 ≥256B 每个独占一个 4K block，全片 14 个；段宽 640B 时 60 点 = 6 段 = 6 块，
`ds_poll`（上一轮 60 点还压着）6 块 + `ds_pull` 6 块 = 12 块，再加失败留下的残段就溢出。
128 点按 640B 切要 16 段 —— **一槽都存不下**。

v13 两处改动：

1. `cfg.lua` 段宽 `SHARD_MAX 640 → 1600`、`SHARD_ROWS 8 → 32`（60 点 3 段 / 128 点 6 段）。
   `probe_block` 的缓存串同步抬到 2048B —— 预检要 1600+96=1696B，落在 1024 以上就会
   掉进 `string.rep` 那条「5 倍膨胀」的路。
2. `shards_save` 见到上一份 header 是 `st≠r`（写一半）时，残段扫到 `SHARD_CLEAN_MAX`(24)
   清掉 —— 原来只按 `old_n` 清，而失败的 header 里 `n=0`，那几块永久泄漏。

单测：`test_cfg_shard.lua` 加了 12)（段数压在块预算里：60 点 ≤3 段、128 点 ≤6 段、
两槽 ≤8 段）和 13)（写一半失败后的残段必须回收）。

### 15.4 一次失败的 apply 会把池子吃掉 ~48KB

`14:17:00` guard 报 `lua 池剩 30960, 扫一次 276232->245696 得 61496`，
`14:20:13` 就变成 `used 294032`（`alloc 2176` 都失败，命令层因此加载不进来，
报的还是那句误导人的 `module "svc/cmd" not found`）。
v13 在 `M._run()` 里落盘之后（成或败）丢一次 cfg 解码缓存 + `collectgarbage`，
并打一行 `apply 后回收: lua=…K` 便于复核。

### 15.5 抓下行原文的办法

设备重连很快（`backoff=1`），PC 用设备 clientId 抢连接往往在 100ms 内被顶掉。
`tools/capture_cmd.js` 支持 `--token <Admin-Token> --reconcile 5`：订阅后自己触发对账。
实测仍会被设备抢先（06:16:45.455 连上 → .532 就被关），所以**更可靠的是设备自己说**：
v13 起 `R:BIND` 直接给 `last_op / last_op_len / last_op_head`。

### 15.6 v14：v13 上真机之后又挖出来的四条

v13 烧上去之后 60 点 `config.apply` **落盘成功、轮询起来了**
（`poll started(pull), regs=60`，485 上每 5s 一帧 `01 03 00 00 00 3c 45 db`）。
同时暴露了下面四条，v14 一起改：

1. **落盘之后还在重发开机缓存的 `node.register`**（真机：落盘 60 点之后设备仍报
   `rows=0`，平台看到的是"这台设备一个点都没有"）。
   `vkboxlite_link.invalidate_node_register()` + `iot` 里清 `S.registered` /
   `S.reg_try_at`，下一拍重造重发。
2. **不认的下行命令把全文打进日志**（按 512B 分段，`未受理帧全文[i-j/n] …`）。
   `R:BIND` 只给前 160 字节，而不认的命令恰恰要看到全文才知道怎么接。
   平台那帧的真名是 **`semantic.apply`**（2484B），v13 之前连名字都拿不到。
3. **块预算顶死时，残段必须【先】清再写**。15:13:18 `ds_pull.1 1557B false`：
   上一份是"写一半"（header `st=w`、`n=0`）却已占了 3 段 = 3 个 4K 块，
   而残段原来只在提交**之后**清 → 写的时候块已经被占着，第一片就拒写。
   现在 `st≠r` 时先扫到 `SHARD_CLEAN_MAX` 清掉再写。
4. **`slot_clear` 里一个 Lua 陷阱**：`local hn, hst = h and shard_of(h)` ——
   `and` 只保留一个返回值，`hst` 永远是 nil，于是"写一半"的残段一个块都清不掉
   （真机 `W:CLRPULL` 清完块数没变）。单测 15) 当场抓到的。

单测新增：`12)` 段数压在块预算里（60 点 ≤3 段 / 128 点 ≤6 段 / 两槽 ≤8 段）、
`13)` 写一半失败的残段必须回收、`14)` 块预算顶死时也存得下（mock fskv 加了
"大值键数上限"）、`15)` `clear_pull` 也要清残段。

### 15.7 v15：重启后"配置在、轮询 0 行"的真凶是 `SLOT_PULL` 没定义

v14 烧上去之后出现了一个更要命的现象：**ds_pull 里 60 行落得好好的
（`R:CFG` 逐行读得出来），`has_pull_cfg()` 也说有，开机却是
`poll started(pull), regs=0`，连 `node.register` 都报 `rows=0`。**

排查顺序（每一步都留了证据）：

1. `shards_load` 对"header 说有 N 段但段没了"会明确报 `分片不全` —— 日志里没有 ⇒ 读得到行；
2. `R:CFG` 把 60 行（addr 0..59 / uint16 / name+alias A1…A60）逐行打出来了 ⇒ **配置扛住了重启**；
3. 模拟器里照 ctrl 的开机路径复现（`load_pull()` → `normalize_poll(cfg, true)`）是好的 ⇒ 不是归一化；
4. 最后在 `bus/ctrl.lua` 里看到 `slot == SLOT_PULL` —— **而 `SLOT_PULL` 在 ctrl 里从来没定义过**
   （它只是 `svc/apply.lua` / `svc/cmd.lua` 里的 local）。Lua 读未定义全局不报错、拿到 nil，
   那个比较恒为 false，于是 **platform 档开机一直去读手动槽 `ds_poll`**。

真机表现分两种：

- `ds_poll` 空、`ds_pull` 有 60 点（就是这次）→ `has_pull_cfg()` 为真但轮询起来 0 行；
- 两槽都有配置 → **platform 档会去采手动档的点**（更坏：采的根本不是平台给的表）。

v15 改动：

1. `bus/ctrl.lua`：真正定义 `SLOT_POLL / SLOT_PULL`，`SLOT` 表也用这两个常量。
2. `iot.lua` 的 `declared_rows()`：platform 档**先读 ds_pull**。原来只看
   `active_cfg()` + `load_poll()`，而注册报文是在 poll 起来【之前】备好的，
   开机那一刻 `active_cfg()` 还是空的 → 必报 `rows=0`。
3. `cfg.lua` 的 `normalize_poll(c, inplace=true)`：中途失败时把 `regs` 放回去。
   原来它先把 `c` 的键全清空、`out.regs` 只在最后一行才写回，任何一步失败都会把
   调用方那张表留成"没有 regs 的半份"，下游 `load_*` 命中缓存就读到 0 行。
4. 新单测 `tests/lua/test_globals_lint.lua`：**未定义全局静态检查**
   （`luac -p -l` 捞 `GETGLOBAL`，比白名单）。带自检 —— 故意造一个未定义全局，
   抓不到就判这条测试失败，免得它悄悄变成"永远绿"。这类 bug 编译期运行期都不报错，
   只能静态抓。`bus/mbus.lua` 是 5.3 语法、luac 5.1 解析不了，会被跳过并在输出里写明。
5. `test_cfg_shard.lua` 加 16)：归一化必须幂等 + inplace 失败不许把表弄成没有 regs。

Lua **35/35 PASS**。

### 15.8 v16：`semantic.apply` 原文 + 第二次下发把 VM 打死

#### 15.8.1 `semantic.apply` 的原文（v14 起的全文日志终于用上了）

```json
{"protocolVersion":1,"requestId":"e8c75dbd…","bindingId":"84a53bf4-…",
 "credentialVersion":3,"operation":"semantic.apply",
 "issuedAt":1796630770,"expiresAt":1796631070,
 "payload":{"generation":0,
   "items":[{"nodeKey":"nk-1","points":[{"id":"A1","label":"A1","unit":""}, …60 个]}]}}
```

就是**平台侧的显示语义**（每个点的 `id / label / unit`）。设备侧**不需要改任何东西**：

- 我们的遥测只发 `id + value + sampledAt + quality`（`vkboxlite.telemetry`），
  `label/unit` 是平台自己的显示数据，设备上没有用武之地；
- 更不能拿 `label` 去改 `row.name` —— `node.register` 是拿 `row.name` 当 `id` 报的，
  改了就把下一次注册的点 id 改了，反而把平台的点映射搞坏。

所以 v16 对这一帧的处理就是**回执**（`operation:"semantic.apply"`、`status:"applied"`，
并把帧里的 `payload.generation` 在顶层和 payload 各带一份）。单测 6b 钉住
"只回执、不许动设备状态"。

#### 15.8.2 第二次下发把 Lua VM 打死（真机 16:01:23）

v15 上第一次验证"重复性"（`release → takeover` 再推一次）时：

```
16:01:23.375  mqtt closing socket            ← 落盘前销毁 client ✔
16:01:23.946  poll stopped                   ← 落盘前停轮询 ✔
16:01:23.961  E/mem ... used 285688, alloc 1184   ← 连 1184B 都给不出
16:01:23.978  Lua VM exit!! reboot in 15000ms     ← pcall 接不住, 直接重启
```

和第一次成功（v13 15:15:39）的区别：**设备已经带着 60 点真实数据轮询了三分半**
（`round 38 ok=38`）。池子 `used 285688/307192` 还剩 21KB，但最大连续块连 1184B 都没有 ——
LuatOS 分配器不合并相邻空闲块，这是"总量够 ≠ 拿得到"的老问题。

v16 在落盘**之前**把这趟用不上的全放掉：

| 放掉什么 | 大小 | 怎么放 |
|---|---|---|
| 报文原文 | 11KB | `on_frame` 解析完 `payload = nil` + `holder.payload = nil`（调用方那张表也别攥着） |
| 缓存的注册报文 | 8KB | 落盘前 `invalidate_node_register()`（落盘后反正要重造） |
| 采集缓存 | 60 行 + id 串 | `collector.clear_all()` —— `poll.stop()` 只清 poll 自己那份，dataCache 一直没人清（ctrl 注释里写着这条漏） |
| 配置解码缓存 | 60 行 ≈ 24KB | base 改走新的 `cfgstore.load_pull_head()`：只解 header（200B），`to_poll` 本来也只读那七个标量 |

#### 15.8.3 开机 `node.register rows=0` 的门槛写错了

v15 给 `declared_rows()` 加的门槛是 `get_mode() == "platform"`，但**注册报文是在
`switch_mode` 完成之前备好的**，那时 ctrl 记的还是 `idle` → 照样 `rows=0`
（真机 15:58:02.774）。v16 去掉门槛：`node.register` 只在 platform 腿才发，
所以"ds_pull 有行就用它"不会串到手动档。

### 15.9 v17：落盘后注册报文重造失败（最后一个设备侧缺陷）

v16 真机三条都过了（开机 `rows=60` / 第二次下发不崩 / `semantic.apply` 有回执），
但落盘之后**注册报文重造一直失败**：

```
16:46:52.632  W/user.iot node.register 报文备制失败(30s 后再试): not enough memory rows=60
16:48:23.484  W/user.iot node.register 报文备制失败(30s 后再试): not enough memory for buffer allocation rows=60
```

原因：链路层在落盘前把缓存的注册报文作废（v16 为了给落盘腾 8KB），下一拍要重造；
而重造走 `declared_rows()` → `cfgstore.load_pull()` —— 那一刻 cfg 的解码缓存
**刚落盘就被放掉**，等于冷解一遍（60 行 ≈ 20KB+），再加 8KB 报文就是 30KB。

v17：`declared_rows()` 先问 **poll 手里正在轮询的那份行**（`poll.get_regs()`）——
落盘那条路本来就是把归一化表直接交给 poll 的，问它要**零分配**，而且那才是
"设备实际在采什么"。只有 poll 没在跑时才回落到 `load_pull()`。

影响面（修之前）：平台改了点表（60 → 80）之后，设备会采 80 个点却一直报旧的 60 个，
直到重启；而且每 30 秒一次失败分配会慢慢啃池子。

### 15.11 v18：保存后软重启 + 开机默认模式跟随（用户定的方向）

**为什么**：这台设备的 Lua 池分配器**不合并相邻空闲块**，跑一段时间就碎成
“总量还剩二十几 KB、连 1184B 连续块都拿不到”。落盘之后要做的下一件事
（平台再推一次 / 重造 `node.register` 报文）全都要连续大块，于是真机上反复
出现“落盘成功，下一步就 `E/mem` / `Lua VM exit`”。
**保存后软重启一次** = 每次保存完池子都是干净的，v16/v17 那些“落盘前腾内存”
退化成双保险。

**三条必须先做的事（顺序不能乱）**：

1. **回执/应答先发出去** —— 平台那条回执在 RAM 里（`S.pending_result`），
   重启就没了 → `run_once` 在“重连后把欠账 + `config.report` 都 publish 完”
   之后留 2s 再返回，`_run` 才 `rtos.reboot()`；手动档由 `cmd` 回完
   `RET:CFG=OK` / `RET:CFINISH=OK` 之后延迟 1.5s 再重启。
2. **fskv 再 save 一次** —— `shards_save` 提交后清残段只 `fskv.set(k,"")`、
   没 flush，不补这一下重启就白清了（fskv 大值块一个都没腾出来）。
   已在 `shards_save` 末尾补 `fskv.save()`，`reboot_now()` 里再兜一次。
3. **boot_mode 对齐到当前模式** —— 切档跟随（下面）已经保证一致，`reboot_now()`
   再兜底写一次（老固件可能留下“运行 platform / 开机 idle”，那样重启完不轮询）。

**开机默认模式跟随（只在保存那一刻）**：用户 2026-12-07 定的口径 ——

| 场景 | boot_mode | 软重启 |
|---|---|---|
| 只切档（`W:MODE=…`）、**没有保存配置** | **不动** —— 开机默认模式只由 `W:BOOTMODE` 单独设，“运行 A、开机 B” 照旧可用 | 不重启 |
| **真的保存了配置**（手动 `W:CFG`/`W:CFINISH`，或平台 `config.apply` 落盘成功） | 重启**之前**把 `boot_mode` 写成**当前运行档**，保证重启完还落在现在这个档 | 重启一次 |

实现：切档那条路一个字节都不改；跟随写在 `svc/apply.lua` 的 `reboot_now()` 里
（只有 commit 成功才会走到），日志 `保存后软重启: boot_mode 跟随=<档>`。

**其它**：
- 自检（`W:APPLYTEST`）走的是同一条落盘路，会把重启置位，但它后面还要读
  `R:STAT` —— `self_test` 末尾显式 `clear_reboot()`。
- 前端：保存成功后不再立刻 `readMode()`（那会变成一条吓人的超时），
  改成 `waitDeviceBack()` —— 轮询重开串口 + `R:INFO` 探活，45s 上限，
  通了再回读；期间不抛异常（保存本身已经成功）。前端 61/61 PASS。

### 15.12 v19：v18 真机两处漏网

v18 真机 18:18 那次“再推一次”整条链是通的（落盘 → `boot_mode 跟随=platform`
→ 1.8s 软重启 → 起来 `rows=60` + 轮询继续），但暴露两处：

1. **回执没发出去就重启了**（真机 18:18:05.822 落盘 → 18:18:05.901 重启，
   间隔 79ms）。`_run` 在落盘那一轮返回后立刻 `reboot_now()`，而回执
   `S.pending_result` 还在 RAM 里、下一轮重连才会 publish → 平台永远收不到。
   v19：`_run` 里加 `and not S.pending_result` —— 还有欠账就不重启，
   等重连后那轮把“回执 + `config.report`”都发完（`run_once` 里已经留了 2s）再重启。
2. **轻量层的 `W:CFG` 不重启**。它走 `cfgstore.save_poll_norm`，不经过
   `svc/apply.commit`，所以“保存后软重启”没置位 —— 而命令层进不来时它就是
   唯一的手动保存入口。v19：保存成功后 `arm_reboot()` + 延迟 1.5s 调
   `apply.reboot_now()`（复用同一份实现，不另写）。

### 15.13 v20：命令层进不来时, 切档/开机档也得能做

v19 真机验完“落盘 → 回执 → 软重启 → 起来照采”之后, 量到一个**结构性卡点**：

- platform 档 60 点在跑时, 池子 `lua 277112/307192`、最大连续块只有 **8~9KB**；
- `svc/cmd` 的**源码 42KB** → 那个状态下它永远加载不进来；
- 于是 `W:MODE`（切回 idle 放开总线）、`W:BOOTMODE`（设开机档）、`R:BOOTMODE`
  （查开机档）全部发不动 —— 设备看起来“锁死在 platform 档”, 收尾只能靠重新烧录。
  前端切档同理会失败（它发的就是这几条）。

v20 把这三条放进轻量层 `svc/probe.lua`, 并把逻辑**只留一份**：

| 命令 | 实现 | 说明 |
|---|---|---|
| `R:BOOTMODE` | `cfg.load_sys()` | 读 `ds_sys.boot_mode`, 与命令层同格式 |
| `W:BOOTMODE=<档>` | `cfg.set_boot_mode()`（新） | 从 cmd 的 `W:BOOTMODE` 整段提出来的: 设档 + 联动清其他槽（manual→清 ds_pull+ds_infer, platform→清 ds_poll+ds_infer, sniff→清 ds_poll+ds_pull, idle→不动配置）。⚠️ 判档用**归一化之后**的值, 不然 “存成 idle 却按 manual 清槽” |
| `W:MODE=<档>` | `ctrl.switch_mode()` | 与命令层同语义同应答（`RET:MODE=OK[;cleared:...;notcleared:...]`），切档仍然**不写** boot_mode |

分派次序（`main.lua`）：这几条**优先命令层**（cmd 的 `W:MODE` 还要作废 `W:CSHARD`
暂存会话, 那套状态在 cmd 里）, 只有 `load_cmd()` 失败时才落回轻量层。

顺带两处收尾：

- `iot` 的 `node.register` 重造：**已置位重启时不再试**。v19 真机 18:35:14 那条
  `报文备制失败: not enough memory` 就是落盘后、重启前那一拍白试的（2 秒后重启,
  开机是干净池子一次就备好）。判据用 `package.loaded["svc/apply"]`，不额外拉模块。
- 单测：`test_cfg_shard` 新增 18) `set_boot_mode`（idle 不清槽 / platform 清手动槽 /
  非法档报错且不动配置）。

### 15.14 平台侧还没打通的（诚实记录）

- **节点一直 `syncState=pending_remote` / `lastAckedGeneration=0`**，
  `config-sync/gateways` 里 `pendingRemote=1 / inSync=0 / reportedRevision=0`。
  试过的回执形状（PC 用设备凭据发 `.../result`）：
  `semantic.apply` 回执、`config.apply` 回执、顶层与 payload 各带
  `generation / ackedGeneration / lastAckedGeneration / appliedGeneration / syncGeneration`
  的"全家桶"，平台**一个字段都不认**。
  重新 `node.register`（owner=platform + 60 点）也不动。
  对照：平台上 `in_sync` 的三个网关（2028 / 21 / 6）节点都是
  `owner=null / unowned=N / syncState=null` —— 也就是"平台没拥有任何点"才算同步。
  **旧设备（网关 2027，产品 185）同样卡在 `pending_remote`**，
  所以这更像平台侧的回执路径没实现/没接上，而不是我们少发了一个字段。
- `semantic.apply`（2484B）设备还不认（v14 只把全文打进日志，等看过原文再接）。
- `POST /devcom/gateway/forceConfigSync/{sn}` 对 `$vkbox/v1` 这条链路不发任何帧
  （只在 `configSyncStatus` 里留一条 `hello-…` 的 pending/timeout）。
- 485 总线上没接从机 → `Rx timeout … Rx n=0`，没有真实数据可上报（外部条件）。
- 网关级物模型/上报服务仍为空（`GET /devcom/gateway-config/5` 无 configId）。

### 15.15 v21：先在 PC 上用正式凭据把文档流程跑通，再回设备

用户定的顺序（比反复烧录快得多）：**PC 模拟 → 通了再移植**。做的事和结论：

**做法**：设备 `W:MODE=manual` 让开平台会话 → `tools/flow_probe.js` 用设备正式
凭据（`vkbox-84a53bf4-…-c3`）连 `wss://dz.voltkun.com/mqtt`，订
`response`+`command`，按文档发 `config.report`，再 `node.register` / `telemetry`
/ `receipt.query`；平台侧用 `/devcom/gateway/5/connection` 和
`/devcom/config-sync/nodes` 判决。

**结论 1（根因确定）**：`config.report` 的**请求体字段发错了**。
设备此前发的是平台**应答**的键（`reportedRevision/desiredVersion/
desiredFingerprint/desiredGeneration/locallyModified`）。平台照样回
`status:applied code:OK`，但版本号一个都没收。改成文档请求字段后：

```
请求 {"preconfigurationSupported":true,"actualRevision":1001,
      "appliedVersion":19,"resources":[],"generation":19}
应答 {"reportedRevision":1001,"appliedVersion":19,"desiredVersion":10,
      "desiredGeneration":null,"locallyModified":true}
平台 GET /gateway/5/connection → config.reportedRevision=1001   ← 之前恒为 0
```

**结论 2（同步键是 `appliedVersion`）**：报 `appliedVersion == desiredVersion`
时 `locallyModified=false`，`actualRevision` 填什么都不影响这个判断。
→ 设备要报的是「上一次应用的 `targetVersion`」。

**结论 3（`result` 这条路是通的）**：`release`+`takeover` 拿到
`config.apply{targetVersion:12, baseRevision:1001}`，PC 按文档回
`result{status:applied,code:OK,appliedVersion:12,actualRevision:1002}`
→ 平台 `config.lastApplyStatus=applied`、`reportedRevision=1002`
（`baseRevision` 就是设备上次报的 `actualRevision`，印证平台确实存了）。
**所以平台确认走 `result`**（用户已与平台确认：两处都兼容，按文档用 `result`）。

**结论 4（平台按 `requestId` 幂等）**：同一 `requestId` 的第二条 `result`
被丢弃、应答直接复用第一条的。排查时踩过：四次"不同参数"实验全返回同一应答，
就是因为探针每次都用 `rq-config-report-0001`。

**结论 5（收数证据接口）**：`receipt.query` 可用，应答
`{nodes:[{nodeKey,nodeIndex,platformSN,state,error}], lastTelemetryAt,
lastHistoryAt, historyState}`；`lastTelemetryAt` 随遥测前进 = 平台真的收到了。

**结论 6（`pending_remote` 仍未解释）**：平台前端语言包把它标成
「Ожидает доставки = 等待下发」（`in_sync 已同步 / pending_local 等待上传 /
pending_remote 等待下发 / conflict`）。上面四条都绿灯后
`declaredRevision` 仍 `null`、`lastAckedGeneration` 仍 0、`syncState` 仍
`pending_remote`；`node.register`（0 基地址、平台快照原样属性）也不动它。
它**不在文档的验收项里**（验收四条：网关已连接、绑定 active、点位有数据、
配置发布回执 applied —— 全部满足），先当作平台内部状态记录。

**结论 7（新挖出的设备缺陷）**：platform(60 点) 切 manual(60 点) 时
**内存不够 → hardfault 重启**。真机日志：`poll stopped` → `lane -> manual` →
`E/mem … used 298560 alloc 10228`（`mqtt.create`）→ `poll crashed …
not enough memory` → 连崩 → 重启。原因是换档时上一档的归一化缓存（≈24KB）
和 `dataCache`（60 行）都没放。

**v21 改动**

| 文件 | 改动 |
|---|---|
| `iot/vkboxlite.lua` | `payload_config_report` 改成文档**请求**字段；新增 `frame_receipt_query` |
| `iot/vkboxlite_link.lua` | 订 `response` 主题；应答落日志（`RPC 应答 op/status/code/desiredVersion/lastTelemetryAt`）并记进 `S.last_rpc/desired_version/reported_rev`；`report_frame` 用 `appliedVersion=上次 targetVersion`、`actualRevision=内容版本`；连上发一次 `receipt.query` |
| `iot/iot.lua` | `config.apply` 回执的 `actualRevision` 从 `baseRevision` 改成**内容哈希**（平台会把它当下一次下发的 base） |
| `bus/ctrl.lua` | 切档时 `cfgstore.drop_cache()` + `collector.clear_all()` —— 两套 60 点表不再同时占内存 |
| `tools/flow_probe.js` | PC 流程探针（report/register/telemetry/receipt/listen+ack） |
| `tools/apply_ack_test.js` | 回执变体探针（rev=base/plus1/target、gen=node/none/payload、topic=result/both） |

单测 35/35 通过；前端不受影响（`E:BIND` 只是多了几个只读字段）。

---

## 15.16 v23：`requestId 非法 (合同 idCharset)` —— 一切平台侧怪现象的根因

### 真机证据（v22-diag，开机 11:32:20）

`node.register` 发出后 440ms，平台回了一帧完整的应答（v22-diag 特意把应答全文打进日志）：

```json
{"protocolVersion":1,"requestId":null,"bindingId":"84a53bf4-…","credentialVersion":3,
 "operation":null,"status":"rejected","code":"INVALID_MESSAGE",
 "payload":{"message":"requestId 非法 (合同 idCharset)"}}
```

- `requestId` / `operation` 都是 **null** —— 平台连“这是什么操作”都认不出来；
- 合同对 `requestId` 有**字符集**约束，我们的 `requestId` 里带了**点**：

```
node.register-6b177a49-0001     ← 前缀是 operation 名，带点 ✗
config.report-6b177a49-0002     ← 同样带点 ✗（所以它从来没被受理过）
rq-receipt-6b177a49-0003        ← 前缀 rq-receipt，没有点 ✓（一直是好的）
```

平台自己签发的 id 是 32 位十六进制（`6a7d225d5e604c43bd043c5af25ad7f0`）。

### 这解释了之前所有“平台不认”的现象

| 现象 | 真相 |
|---|---|
| `config.report` 回了 `applied/OK` 但 `reportedRevision` 一直不动 | 那是 **PC 探针**（id 无点）的结果；设备的 `config.report` 每一帧都被拒 |
| `node.register` 之后平台 `declaredRevision=null`、`lastAckedGeneration=0`、`syncState` 卡 `pending_remote` | `node.register` 从未被处理 |
| 遥测、`receipt.query` 都正常 | 遥测没有 `requestId`；`receipt.query` 的 id 无点 |

### 第二个真问题：注册报文的时间窗是 27 年前的

同一轮日志里：

```
pub request 8301B t=850015944s前 {"nodes":[{"nodeKey":"nk-1",…
```

`850015944s ≈ 26.9 年` → `issuedAt ≈ 2000-01-01`。因为这份报文是**开机 0.73s** 就造好缓存的，
那时 RTC 还没被 NTP 校准（3.4s 才 `TIME_SYNC`）。而设计是“重试只重发缓存的那一份”，
于是这一帧会带着 2000 年的时间窗一路重发到重启。

### v23 改动

| 文件 | 改动 |
|---|---|
| `iot/vkboxlite.lua` | `req_id()` 把前缀里非 `[%w_-]` 的字符换成 `-`（`node.register` → `node-register`）。点没了，字符集合法 |
| `iot/vkboxlite_link.lua` | 新增 `CLOCK_MIN=1600000000`（2020-09）；`prepare_node_register` 记 `REG.issued`；`publish_node_register` 发之前查两道：① 时钟 < 2020（没对时）不发 ② 报文签得超过 240s（`expiresAt` 是 +300s）不发 —— 给了 `rows` 就**现签一份**，没给就报 `stale` |
| `iot/iot.lua` | 开机 0.7s 若还没对时，**不签**注册报文（日志：`时钟还没对(2000 年): node.register 留到连上再签`），等连上后由 tick 现签；tick 的 30s 重签路径同样加了时钟门槛；收到 `stale` 就拿 `declared_rows()` 现签重发并打日志 |
| `tools/flow_probe.js` | 新增 `--dotid`：故意发带点的 `requestId`，用来在 PC 上复现该拒绝 |
| `tools/con_cmd.js` | 新增：单串口发控制台指令（`node tools\con_cmd.js --port COM4 "R:INFO"`） |

`actualRevision` 顺带修成能解析十六进制：`b.revision` 是 8 位 hex（`rev(rows)`），
`tonumber("a1b2c3d4")` 得 nil 所以以前一直报 0；现在 `tonumber(v, 16)` 兜一次。

单测 35/35（新增：`req_id` 不许带点、`config.report` 的 id 不许带点、
时钟没对/签过 240s 一律不发且能自愈重签）。

### 15.17 v24 —— platform 档的内存必须让给链路（2026-12-09 真机）

**现象**：v23 烧好后，设备 SN/配置/绑定都补上，`W:MODE=platform` 返回 OK，但日志里：

```
E/mem memory allocation failed total 307192, used 290752, alloc 10228
W/user.vkboxlite reconnect in 1 s: nil      ← 一直重试，最多退到 128s
RET:MEM=mode:platform lua:291200/307192 sys:65/198K max:2048 fail:3072
```

`connected=false / tx=0 / tries=N`，平台侧 `reportedRevision` 不动。

**根因**：`svc/cmd` 命令层（源码 42KB → 编译进堆 ~69KB）在 platform 档还常驻。
触发路径很普通：**前端连上先读设备信息（`R:INFO` 等）→ 命令层被按需加载 →
用户再点 platform**。此时池里只剩 2KB 最大连续块，而 `mqtt.create` 要 10.2KB，
`node.register` 备制要 ~8KB —— 两样都拿不到，链路永远建不起来。

也就是说：**只要用户先在前端看过设备信息，再切 platform，就 100% 连不上平台。**
这解释了「PC 模拟全绿、真机 platform 死活连不上」的差异（PC 探针不用设备命令层）。

**修法（v24）**：platform 档的链路优先，命令层整个让出。

| 文件 | 改动 |
|---|---|
| `main.lua` | 新增 `free_cmd()` 并导出 `_G.vkbox_free_cmd`：`cmd_mod=nil`、`cmd_tried=false`、`package.loaded["svc/cmd"]=nil`、两次 `collectgarbage`；`vcom_handle` 里**platform 档直接不加载命令层**（只走 probe 子集，其它指令回 `RET:FAIL:...:platform 档不加载命令层...先 W:MODE=idle`） |
| `iot/iot.lua` | `pull_start()` 的 platform 分支在 `lk.start()` 之前 `pcall(_G.vkbox_free_cmd, "platform")` |
| `svc/probe.lua` | 新增 `R:MODE`（同 `ctrl.status()`）、`W:PULLCFG`、`R:PULLCFG` —— 前端在 platform 档每秒/按需要用的三条 |
| 前端 | platform 档不再调 `readCfg` / `readMqtt`（R:CFG / R:MQTT 是命令层才有的），平台页只显示 R:STAT / R:BIND / R:MODE 能给出的信息；点「读取配置」会明说原因 |

**代价**：platform 档用不了完整命令层（这是设计约束，原来就有：60 点跑起来时
命令层源码都进不来）。现场收尾/切档仍可用 probe 子集。切回 idle/manual 后
`cmd_tried=false`，下一条指令会按需重新加载。

**复测顺序**（重要）：
1. 烧 v24（无调试信息）→ 开机（boot_mode 还是 platform 也行）；
2. `W:MODE=platform` → 看日志 `cmd 层已让出(platform)` 和 `R:MEM` 的 `max:`；
3. 期望 `mqtt.create` 成功 → `conack` → `subscribed=true` → `node.register` 发出；
4. `R:BIND` 里 `connected:true`、`last_rpc=node.register/registered`。



