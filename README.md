# VKBoxLite

VKBoxLite = **Air780EP（LuatOS / Lua）上的 485 采集网关固件** + **Electron 配置工具** + **`$vkbox/v1` 平台接入**。

目标：一台网关稳定采集 **≥ 60 个 Modbus 寄存器点**，既能在 **manual 档**（用户自己的 MQTT broker）独立跑，也能在 **platform 档** 接入自研平台（`dz.voltkun.com`）由平台下发配置、接收遥测。

> 这份 README 是给「第一次进仓库的人 / AI」看的：先看这里，再按 §11 的文档顺序深入。
> 最近更新：2026-12-09（固件 v23）。

---

## 1. 一分钟理解

```
        485 总线 (Modbus RTU)                    4G / MQTT
  ┌──────────┐  帧   ┌──────────────────┐   ┌────────────────────┐
  │ 从站设备 │◄─────►│  VKBoxLite 网关   │──►│ manual: 用户 broker │
  │ (slave)  │       │  Air780EP + Lua  │   │ platform: $vkbox/v1 │
  └──────────┘       └──────────────────┘   └────────────────────┘
                            ▲
                            │ USB 串口（控制台 115200）
                     ┌──────┴───────┐
                     │ Electron 配置工具 │
                     └──────────────┘
```

- **设备不跑 JSON 库解析大帧**：遥测/注册报文都是「流式拼字符串」，受内存限制（见 §5）。
- **两套配置各自独立存放**：`ds_poll`（manual）、`ds_pull`（platform）、`ds_infer`（sniff 推断表）。
- **平台协议是新写的** `$vkbox/v1`，旧平台 `/sys/thing/...`（U1~U7/D1~D4）已从设备侧和前端一起摘掉。

---

## 2. 仓库结构

```
firmware/                 设备侧 Lua（烧进设备 script 区，256KB 上限）
  main.lua                入口：BUILD_ID、启动阶段日志、命令分派（probe 轻量层优先）
  core/config.lua         配置模型 / MAX_REGS=128 / 归一化
  cfg.lua                 配置持久化(fskv 的 ds_poll/ds_pull/ds_infer/sys) + 切档清槽
  bus/ctrl.lua            模式仲裁 idle/manual/platform/sniff，切档互斥
  bus/poll.lua            485 轮询采集（Modbus 主机）
  bus/mbus.lua            帧编解码、数据类型
  bus/mon.lua             sniff 旁听 + 自动识别/推断
  data/collector.lua      点位值缓存（按 alias 当键）
  iot/iot.lua             档位与链路的总调度：config.apply 落盘、declared_rows 等
  iot/vkboxlite.lua       协议纯函数：拼帧(payload/frame_*)、信封、流式扫描、revision
  iot/vkboxlite_link.lua  MQTT 会话：连/订/发、response 面、注册报文缓存、receipt.query
  iot/manual.lua          手动档 MQTT（用户自己的 broker）
  svc/apply.lua           配置提交 + **软重启**（boot_mode 跟随就在这里）
  svc/cmd.lua             全量命令层（W:CFG / R:VAL / W:MODE ...，源码 ~42KB，按需加载）
  svc/probe.lua           轻量层命令（装满 60 点时也能用的 R:/W: 子集）
  svc/guard.lua           看门狗/心跳日志
  svc/sn.lua              SN 存储与烧号

frontend/                 Electron 配置工具（渲染进程是纯 JS，无框架）
  renderer/index.html     UI（首页 / 运行模式 / manual / platform / sniff）
  renderer/app.js         模式切换、状态轮询、确认弹窗、导入导出
  renderer/cfg.js         485 配置表读写、分片上传、平台绑定、平台状态
  renderer/mqtt.js        MQTT 配置（manual broker / 首页自动上报）
  renderer/reg.js         寄存器行模型与类型宽度
  protocol.js             串口命令编码/解码（W:/R: + RET: 解析）
  tests/                  62 个纯 node 测试（node tests/run.js）
  main.js / preload.js    主进程、串口 IPC

tests/lua/                Lua 单测（cmd /c tools\run_lua_tests.bat，35 个文件）
tools/                    开发/现场工具（见 §10）
docs/                     设计与现状文档（见 §11）
build/lua_burn/           烧录快照（prep_burn 生成；git 已跟踪但 build 在 .gitignore 里）
.local/                   本机凭据与测试配置（不入库：pair_*.json、cfg_poll_*.json）
```

---

## 3. 运行档（模式）

| 档 | 含义 | 配 485 表 | MQTT |
|---|---|---|---|
| `idle` | 不主动驱动总线，只响应前端 | 保存到 `ds_poll`（内存余量最大，大表建议在这档保存） | 不连 |
| `manual` | 设备作 Modbus 主机，按手配表轮询 | 用 `ds_poll` | 连**用户自己的** broker |
| `platform` | 连 `$vkbox/v1` 平台，配置由平台下发 | 用 `ds_pull`（只读，平台写） | 连平台（绑定凭据） |
| `sniff` | 只收听总线，自动识别波特率/从站/寄存器 | `ds_infer`（推断表） | 不连 |

**关键口径（用户已定，别改）**

1. **`boot_mode`（开机默认模式）只在「配置真的保存了」那一刻跟随当前运行档**（`svc/apply.lua` 的 `reboot_now`）。单纯切档 `W:MODE` **不写** `boot_mode`。
2. **`W:BOOTMODE` 会顺手清掉别的档的配置**（同一时刻只留该档）：
   - 设 manual → 清 `ds_pull` + `ds_infer`
   - 设 platform → 清 `ds_poll` + `ds_infer`
   - 设 sniff → 清 `ds_poll` + `ds_pull`
   - 设 idle → 只改值，不动配置
   前端在设置前会弹确认说明这一点。
3. **保存配置后设备会软重启一次**，三前提必须都做：① 回执先发 ② `fskv.save()` ③ `boot_mode` 对齐当前模式。

---

## 4. `$vkbox/v1` 平台协议要点

### 4.1 Topic

```
$vkbox/v1/b/<bindingId>/c/<credVer>/request          设备 → 平台（RPC 请求）
$vkbox/v1/b/<bindingId>/c/<credVer>/cmd              平台 → 设备（下发）
$vkbox/v1/b/<bindingId>/c/<credVer>/telemetry/<node> 设备 → 平台（遥测）
$vkbox/v1/b/<bindingId>/c/<credVer>/result           设备 → 平台（回执）
$vkbox/v1/b/<bindingId>/c/<credVer>/resp             平台 → 设备（RPC 应答）
```

`bindingId` 形如 `vkbox-84a53bf4-…-c3`，`credVer` 当前 3。

### 4.2 信封（请求统一）

```json
{"protocolVersion":1,"requestId":"rq-xxx","bindingId":"b-xxx",
 "credentialVersion":3,"operation":"<op>","issuedAt":<秒>,"expiresAt":<秒>,"payload":{...}}
```

**三个坑（都踩过，别再踩）**：

1. **`requestId` 字符集**：合同 `idCharset` 不允许 `.`。拿 operation 名当前缀会生成 `node.register-…` → 平台直接回
   `{"requestId":null,"operation":null,"status":"rejected","code":"INVALID_MESSAGE","payload":{"message":"requestId 非法 (合同 idCharset)"}}`
   现在 `req_id()` 会把非 `[A-Za-z0-9_-]` 换成 `-`。
2. **`issuedAt/expiresAt` 是秒，不是毫秒**；且开机最初 ~2.3s 内 RTC 还停在 2000-01-01（NTP 之后才对时），
   这时签出来的帧时间窗差 27 年 → 平台不认。固件现在 `CLOCK_MIN=2020-09`：时钟没对不签不发；签过 240s 自动重签。
3. **平台按 `requestId` 幂等**：同一个 id 只认第一条，后续复用应答。做探针时每次必须换唯一 id。

### 4.3 主要操作

| operation | 方向 | 说明 |
|---|---|---|
| `config.report` | 设备 → 平台 | 请求体是**文档请求字段**：`preconfigurationSupported/actualRevision/appliedVersion/resources/generation`（不是平台应答那套 `reportedRevision/desiredVersion`） |
| `config.apply` | 平台 → 设备（`cmd`） | 下行 `targetVersion/baseRevision/scope/configSnapshot`；设备落盘后**回 `result`**（平台两处都兼容，按文档走 `result`） |
| `node.register` | 设备 → 平台 | 节点 + 属性清单（`revision` 是内容哈希） |
| `telemetry/<node>` | 设备 → 平台 | 无 operation/requestId 的独立帧 |
| `receipt.query` | 设备 → 平台 | 连上后问一次「平台收到我的数据没有」 |

**同步语义**：`appliedVersion == 平台 desiredVersion` → 平台侧 `locallyModified=false`；
`actualRevision` 是我们上报的内容哈希，平台只把它存成**下次下发的 `baseRevision`**（不是当前版本）。

### 4.4 平台侧判定入口（现场排查用）

- `GET /prod-api/devcom/gateway/{id}/connection` → `config{lastApplyStatus,desiredVersion,reportedRevision}`、`evidence{lastTelemetryAt,historyState}`、`platformConnected`
- `GET /prod-api/devcom/config-sync/nodes?productId=190` → `declaredRevision/syncState/generation/lastAckedGeneration`
- 都需要 `Authorization: Bearer <管理员 token>`。

---

## 5. 设备端硬约束（改代码前必读）

- **Flash/内存**：script 区 256KB；fskv 文件系统 128KB；Lua VM 307192B。
- **60 点在 platform 档跑起来后，最大连续块只剩 8~9KB** —— 所以：
  - 命令层 `svc/cmd.lua`（源码 42KB）**加载不进来**，现场收尾用的 `R:/W:` 子集放在 **`svc/probe.lua` 轻量层**（`R:MEM/R:STAT/R:BIND/R:BOOTMODE/W:MODE/W:BOOTMODE/W:CFG/W:CLRPULL/W:RESERVE`）。
  - **注册报文只在内存干净时（开机/连上后）造一次缓存起来**，之后重试只重发；帧过期才重签。
  - 切档要 `cfgstore.drop_cache()` + `collector.clear_all()`，否则两套 60 点表并存 → OOM/hardfault。
- **配置行上限 128**（`core/config.lua MAX_REGS`）。一行可带多个地址（count ≤ 125）；前端保存前先拦 >128 行。
- **数据类型宽度**：uint16/int16=1，uint32/int32/float32=2，uint64/int64/float64=4；`count` 必须是宽度的整数倍。
- **平台快照是 0 基地址**（文档口径），手动表此前是 1 基 —— 别混。

---

## 6. 命名约定

- **含 `vkbox` 的文件/代码标识一律改成 `vkboxLite`**（L 跟随前导 V）。
- **刻意保留不改**：
  - `$vkbox/v1` topic（平台协议常量）
  - 平台签发的 ID：`vkbox-84a53bf4-…-c3`
  - 密码值 `VKBOXGW2026KEY`
  - Electron `appId: com.vkboxconfigtool`
  - 品牌串 `VKBoxLite`

---

## 7. 开发与测试

```powershell
# Lua 单测（35 个，用 LuatOS PC 模拟器跑一部分）
cmd /c tools\run_lua_tests.bat
cmd /c tools\run_lua_tests.bat tests\lua\test_vkboxlite.lua   # 单个

# 前端测试（62 个纯 node）
cd frontend; node tests\run.js

# 生成烧录快照（build\lua_burn，并同步 LuaTools 工程清单）
cmd /c tools\prep_burn.bat
```

- 前端测试是**源码正则断言**（检查 app.js/cfg.js/index.html 里确实有某段逻辑/文案）。改动旧文案时，同步改对应断言，并在测试里写清为什么改。
- Lua 测试用 `luatos-pc.exe`（32-bit）跑一部分内存敏感用例。
- 提交：`git add -A firmware build tests tools docs`；commit message 含中文时用 `-F 文件`（PowerShell 管道会乱码）。

---

## 8. 真机验证流程（现场）

### 8.1 烧录

- **只能选「无调试信息」**（带调试信息会吃掉 ~51K 脚本区并增加 ~22K 内存压力）。
- 烧 `build\lua_burn`（24 个文件），**不要**直接烧 `firmware/`。
- 烧完看日志首行 `boot ===== VKBoxLite v1.0.2 (<BUILD_ID>) =====`，`BUILD_ID` 必须和预期一致。
- 烧录前先跑一次 `prep_burn`（改完 firmware 后不重跑 = 烧旧代码）。

### 8.2 platform 档验收四条

1. 开机日志 `rows=60` / `regs=60`；
2. `RPC 应答 op=config.report status=applied`（平台 `reportedRevision` 变成设备报的值）；
3. `release → takeover` 全链路：平台下发 `config.apply` → 设备落盘 → **回执先发** → 软重启 → 回来 `rows=60`；
4. 平台 `/connection` 显示 `lastApplyStatus=applied`，`evidence.lastTelemetryAt` 持续前进。

### 8.3 测完必须复原

- `W:MODE=idle`（清测试点 + 放开总线）
- `W:BOOTMODE=idle`
- 关闭串口、无残留进程；还原 `C:\Windows\System32\drivers\etc\hosts`（备份 `hosts.vkboxbak`）

> 用户判断标准：**"一次测试有效果不代表已经成功了"** —— 复现两次以上才算过。

---

## 9. 当前进度（2026-12-09）

### 已完成

- 固件 v23（`BUILD_ID=2026-12-09-vkbox-v23`）：`$vkbox/v1` 全链路（config.report / config.apply / result / node.register / telemetry / receipt.query）、软重启、切档清缓存、轻量命令层。
- **PC 端按文档全流程跑通**（用设备正式凭证连 `wss://dz.voltkun.com/mqtt`）：report → register → telemetry → apply+result → receipt.query 全部被平台受理。
- 平台侧档案修复：网关 5 → 设备 102427 → 产品 190 → 节点 `nk-1`（60 点 A1…A60）。
- **v23 修掉两个根因**：① `requestId` 带点被平台判 `INVALID_MESSAGE`（导致 `node.register`/`config.report` 从未被受理）；② 注册报文在未对时时冻结，时间窗差 27 年。
- 前端页面逻辑对齐新语义：platform 只显示「已连平台/等待下发」；保存后回读并提示 `boot_mode` 已跟随；`W:BOOTMODE` 清槽提前告知；平台绑定面板显示 `connected/revision/appliedVersion/desired_version/last_rpc`；保存前 128 行预检。
- 单测：Lua **35/35**、前端 **62/62**。

### 进行中

- **v24 待烧录验证**（`BUILD_ID=2026-12-09-vkbox-v24`）：修复「前端先读设备信息 → 再切 platform → 命令层占 69KB → `mqtt.create` 拿不到 10.2KB 连续块 → 永久 `reconnect: nil`」。
  做法：进 platform 时 `free_cmd()` 卸掉 `svc/cmd`，platform 档不再加载命令层；`svc/probe` 补 `R:MODE / R:PULLCFG / W:PULLCFG`，前端 platform 页只用轻量层能给的（R:STAT / R:BIND / R:MODE）。
- 2026-12-09 已补回设备 SN（`W:SN=VL20261012001`）与 60 点 `ds_poll`、平台绑定（credVer 3），等 v24 烧录后跑 §8.2 四条。

### 阻塞 / 已知问题

- **命令层与平台链路抢内存（v24 修）**：`svc/cmd`（源码 42KB，编译进堆 ~69KB）只要被前端指令触发加载，platform 档就再也建不起 MQTT（`mqtt.create` 要 10.2KB 连续块，池里只剩 2KB）。所以 platform 档**不加载命令层**，只用 `svc/probe` 子集（`R:MEM/R:STAT/R:BIND/R:MODE/R:BOOTMODE/R:PULLCFG`、`W:MODE/W:BOOTMODE/W:CFG/W:CLRPULL/W:PULLCFG`）。
- `syncState=pending_remote`、`declaredRevision=null`、`lastAckedGeneration=0` —— 待 v24 真机跑通 `node.register` 后复查（此前判断是 requestId 被拒导致）。
- 网关级物模型/上报服务仍为空（`GET /devcom/gateway-config/5` 无 configId），不影响设备侧接入。
- `node.register` 的属性字段还不完整（缺 `valueType/unit/decimals/source`、`modbus.{byteOrder,signed,scale,offset}`），受 8~9KB 连续块约束，需要评估帧大小。
- PC 端不能用带后缀的 clientId（`-pc` → CONNACK rc=5）；PC 探针要和设备抢同一个会话时，先把设备 `W:MODE=manual`。
- 自助配对（HTTP claim → MQTT prepare/activate → 落盘）还没进前端 UI，目前用 `tools/pair_probe.js` + `W:BIND`。

### 下一步

1. 重新给设备烧 SN / 写绑定 / 下发配置，按 §8.2 跑 v23 四条。
2. `node.register` 补齐属性字段（注意帧大小）。
3. 自助配对流程收进前端「平台绑定」面板。

---

## 10. 工具（tools/）

| 工具 | 用途 |
|---|---|
| `prep_burn.bat` | 生成 `build\lua_burn` 烧录快照 + 同步 LuaTools 工程清单 |
| `run_lua_tests.bat` | Lua 单测 |
| `con_cmd.js` | 往控制台串口发指令并回显：`node tools\con_cmd.js --port COM4 "R:INFO"` |
| `port_probe.js` | 扫所有串口找控制台（慢，应急用） |
| `cfg_write_light.js` | 直接写一份 485 配置到设备（`--file ... --port COM4`） |
| `verify60.js` | 60 点采集验收 |
| `flow_probe.js` | PC 上按文档跑 report/register/telemetry/receipt/listen+ack；`--dotid` 可复现 requestId 被拒 |
| `apply_ack_test.js` | 回执变体探针（rev/gen/topic 组合） |
| `pair_probe.js` | 平台配对（claim → prepare → activate），产出 `pair_*.json` |
| `bind_probe.js` | 把 `pair_*.json` 写进设备（`W:BIND`） |

---

## 11. 文档阅读顺序

1. `docs/project-status.md` —— 项目现状/决策记录（本 README 的详细版）
2. `docs/vkbox-v1-gap.md` —— `$vkbox/v1` 协议对照与逐版改动（§15 是 v13~v23 全记录，踩坑都在这）
3. `docs/real-device-e2e.md` —— 真机联调记录
4. `docs/simulator-e2e.md` —— PC 模拟器/纯函数测试怎么跑
5. `docs/plan.md` —— 历史计划（很长，按需检索）
6. `V1_TEST_CHECKLIST.md` / `V1_TEST_STATUS.md` —— 验收清单与状态

---

## 12. 环境与工具坑（Windows）

- **日志是 GBK**：`D:\LuaTools\log\trace_<date>_<time>.txt`，PowerShell 里用 `-Encoding Default` 读；grep 时用 ASCII 关键字（中文在控制台会乱码）。
- **串口**：设备控制台是 VUART（设备侧 `COM32`），经 USB-TTL 到 PC（历史上是 `COM4`）；日志走 USB CDC（`COM6`）。端口号会变，先 `node tools\con_cmd.js` 试。
- **raw 串口**：同一端口同时只允许一个程序打开（LuaTools 占着日志口时前端连不上日志口）。
- **LuaTools 开着也能烧**，但它退出时会用内存里的文件清单覆盖 ini —— 文件增删后最好关掉再 `prep_burn`。
- **前端启动**：`frontend\start.bat`（开发）或 `frontend\build.bat`（打包）。
- **git**：`build/` 在 `.gitignore` 里但已被跟踪，`git add -A firmware build ...` 才能带上快照；工作区有未跟踪临时文件（`.tmp_*`）不要删。

---

## 13. 一句话给 AI 的提醒

> 这个项目的坑几乎都在「**时序 + 内存 + 协议字符集**」三件事上：
> 开机 2.3s 内的 RTC 是假的；60 点跑起来后只剩 8~9KB 连续块；平台对 `requestId`/时间窗/请求字段很挑。
> 改任何一帧之前，先看 `docs/vkbox-v1-gap.md` §15 里对应版本的记录，再跑两侧单测。
