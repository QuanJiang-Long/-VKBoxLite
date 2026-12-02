# VKBoxLite 项目现状（截至 2026-12-01）

> 这份文档是**交接/复盘用的单一来源**：现在到哪一步、哪些是实测、哪些还没验、
> 卡在哪、下一步做什么。历史细节仍在 `docs/real-device-e2e.md` §8（逐轮真机记录）
> 和 `firmware/README.md`（设计取舍与坑）。数字全部来自真机（COM4，非模拟器）。

---

## 0. 一页速览

| 项 | 状态 |
|---|---|
| 60 个寄存器点能不能**存进设备** | ✅ 能（7 片 × 640B 分片，`CFINISH=OK`，重启后 `regs:60`） |
| 60 点能不能**读回来** | ✅ 能（`R:CFG` / `R:REG` / `R:VAL` 都出 60 行） |
| 60 点能不能**切 manual 起轮询** | ✅ 能（`poll.rounds` 持续增长，连打 12 次 `R:VAL`（约半分钟）稳定） |
| 前端**一键导入 60 点** | ⚠️ 上一版固件会"保存失败"（水位闸拒），已修，**待烧录验证** |
| 60 点 + IoT **长期稳定** | ⚠️ 余量只有 ~16KB，跑十几分钟会自己复位；已加 iot 退避，**根治要靠合宙**（调大 Lua 池 / `mobile` 可卸载） |
| 真机 485 采集（P4） | ⛔ 无 Modbus 从站，未测 |
| 真机 4G + MQTT（P5） | ⛔ 无 SIM 卡（`csq:99`），未测 |
| 本地回归 | ✅ Lua 31/31，前端 60/60 |

**一句话**：60 点的"存 / 读 / 存进 flash / 起轮询"这条路已经打通并有实测证据；
剩下的是**内存余量太薄**（设备侧 307KB 池子的硬约束）和**前端一键导入的最后一格**
（已修，等一次烧录验证）。

---

## 1. 项目组成

| 目录 | 职责 |
|---|---|
| `firmware/` | 设备侧 LuatOS 脚本（Air780EP / EC618），行协议 `CMD\r\n → RET:...\r\n`，115200 |
| `frontend/` | Electron 配置工具（串口 + 485 表 + MQTT + 推断表/sniff） |
| `tools/` | 烧录前瘦身 `prep_burn`、真机验收脚本 `mem_scale_e2e`、Lua 单测 `run_lua_tests` |
| `tests/lua/` | 设备侧单测（31 个），部分跑在 LuatOS PC 模拟器上 |
| `docs/` | 真机验收记录、模拟器说明、本文件 |

关键脚本：

```
tools\prep_burn.ps1                 # 生成 build\lua_burn（去注释/去缩进，行号不变）
tools\run_lua_tests.bat [file]      # Lua 单测（自动选 plain lua / LuatOS 模拟器）
node tools\mem_scale_e2e.js --port COM4 --launch --sizes 60   # 真机规模验收
frontend> node tests\run.js         # 前端单测（60 个）
```

---

## 2. 目标与判定口径

- 用户目标：**最少 60 个寄存器点**，优先把 `manual` 档跑通（真机验收）。
- FAIL = 软件本应通过但没通过；SKIP = 外部条件不足（无从站 / 无 SIM / 无 DBG 口）。
- 硬件条件不具备的项先不测，不占 FAIL。

---

## 3. 内存账本（全部实测，单位字节）

| 场景 | `used/total` | 余量 | `max` 连续块 | 备注 |
|---|---|---|---|---|
| 开机 idle（SN 空） | 267504 / 307192 | 38.8K | 12288 | 干净基线 |
| 开机 idle（SN 有、iot 未热身） | 268920 / 307192 | 37.3K | 12288 | |
| idle 稳态（iot 每 10s 抖一次） | 265928 ↔ 275632 | 30–40K | 8192 | **振荡**，是 mobile 的临时串，会自己还 |
| idle + 60 行配置（提交后） | 278552 / 307192 | 28.0K | 8192 | 行本身 ≈ 5.4K |
| manual + 60 点运行 | 291144 / 307192 | **16.0K** | **3072** | 能跑，但薄 |
| 崩溃复位后（坏水位） | 296712–298064 | 9–10K | 2048–3072 | **只有断电重上电能恢复** |

**单笔代价（11-27/11-28 真机量）**：

| 动作 | 代价 | 性质 |
|---|---|---|
| 60 行分片提交（idle） | **+5.6KB** | 272976 → 278552 |
| 60 行分片提交（manual，轮询在跑） | **+17.6KB** | 284152 → 301624 |
| `W:MODE=manual` 起 60 点轮询 | +12.6KB | 278552 → 291144 |
| `R:REG` 旧实现（`pollmod(true)`） | **+14KB** | 把 poll/mb/collector 整条链常驻 |
| 首次 `R:NET` / `R:INFO` | +10.8KB（2.5s 后回 ~8.6K） | 瞬时，非泄漏 |
| `iot` 无卡时每次 `net_ready()` | +6KB（临时） | 每 10s 一次 → 已改退避 |
| `W:MODE=idle`（清 60 行配置） | −2.5~5.4K | 行是紧凑行（5 槽） |

**Lua 池 = 307192（固定）**，sys 池 198K 只用 ~65K。池外那 ~130K 用不上 ——
这是目前最大的结构性约束（见 §7 问题 1）。

---

## 4. 设备侧协议与关键常量

行协议（115200，`CMD\r\n` → `RET:...\r\n`），单条命令 rx 缓冲约 4096B。

| 常量 | 值 | 位置 |
|---|---|---|
| `UP_PIECE_MAX` | 2048 | `firmware/svc/cmd.lua` |
| `UP_PIECES_MAX` | 32 | 同上 |
| `UP_ROWS_MAX` | 200 | 同上 |
| `SHARD_ROWS` | 8 行/分片 | `firmware/cfg.lua` |
| `SHARD_MAX` | 640B/分片 | 同上 |
| `FSKV_VALUE_MAX` | 4096B | 同上 |
| 前端 `SHARD_LIMIT` | 640B（与固件同宽） | `frontend/renderer/cfg.js` |

分片上传时序：

```
W:CBEGIN=<片数>,<单行预算字节>     → RET:CBEGIN=OK max:<连续块> used:<已用>
W:CSHARD=<i>/<n>,<JSON 行数组>     → RET:CSHARD=i=OK        （按序，可重发同一片）
W:CFINISH=<n>,<cfg 去掉 regs>       → RET:CFINISH=OK         （校验 + 落盘 + 起轮询）
W:CSABORT                           → RET:CSABORT=OK         （放弃，退回轮询）
```

60 点 ≈ **7 片 × 640B**。

---

## 5. 已修的病灶（时间线，含提交号）

| 提交 | 修了什么 | 现场症状 |
|---|---|---|
| `fd727e2` | `R:VAL` 改流式逐行写；`R:REG` 能拿到正在跑的 poll；切档不再被陈旧 `stall` 重启；`sn.lua` uid 控制字符转义 | 前端一接上就复位 / `R:REG` 回 `[]` / idle→manual 被重启 |
| `133b74f` | 无卡（拿不到 csq）不再建 MQTT 客户端；分片 1200→640B；失败路径收垃圾 | 无卡时白吃 ~20KB 不归还 |
| `d176f50` | `W:CBEGIN` 加**提交余量闸**；`W:CFINISH` 成功后水位 <16K 补一轮 GC；前端上行期间按住首页轮询 | `CFINISH=OK` 后 1 秒设备掉线（提交完 `max:0`） |
| `da91bfb` | `R:REG` **不再拉 poll**（改读 flash，省 14KB）；余量闸**按档位算**（idle 7K / manual 16K 底座）；闸拒后 30 秒内禁止"第 1 片自己开会话"绕过；`iot` 无网**指数退避** 10s→5min；`mem_scale_e2e` 改 idle 导入 + 起轮询验证 | 前端打开 485 页就吃掉 14KB → 导入 60 点被闸拒；兼容路能绕过闸；291K 跑十几分钟复位 |
| `f3f6dc2` | （当前 HEAD）烧录快照 = `da91bfb` | 工具口径 244KB，余 12KB |

**烧录基线**：固件源码 `da91bfb`，快照提交 `f3f6dc2`（`build\lua_burn`，
工具口径 244KB、余 12KB）。仓库 HEAD 还会往前走（文档提交不影响快照）；
烧之前以 `build/lua_burn.stamp.txt` 里的 `git HEAD` 为准。

---

## 6. 还没解决的问题

### 6.1 60 点 + IoT 的余量只有 ~17KB（最主要）

- 12-02 实测（无 SN、manual、60 点、轮询在跑、**已有数据**）=
  **290.1K/307192，余 ~17.1K**（`guard lua 池剩 17112`，最低见到 15440）。
  12-01 同场景是 287.6K/余 19.6K —— 两次差 ~2.5K，属于正常的对象/碎片抖动，
  说明**真实余量就是 17K 上下**，别按 19.6K 规划。
- 首次采到数据那一拍会 +9.6K（`dataCache` 60 行：279.9K → 289.5K），之后稳定。
- idle（60 行配置在 flash、无 SN）≈ 270K，余 ~37K —— 所以"切 idle 再保存"
  才能过闸（CBEGIN 实测 free 37.3K）。
- ⚠️ 反过来，"**轮询跑着 → 改配置 → 直接保存**"仍然过不了闸：manual+60 只有
  17.1K，闸门要 22K。而且 `W:MODE=idle` 会**清掉 manual 配置**，等于每改一次
  都得重新导入。这个流程迟早要改（保存时先 `poll.stop` + 腾缓存，而不是让
  用户手动切 idle）。
- 设备靠这 17K 跑，任何一次大分配（iot 的 `mobile.csq()` +6KB、`R:VAL` 编码、
  碎片）都可能压死 VM。
- 已缓解：iot 无网退避（10s→5min），把"每 10 秒撞一次"降到"每几分钟撞一次"。
- 未根治：这是池子大小问题，不是某条命令的问题。
- ⚠️ **60 点 + MQTT 目前装不下**：manual+60 已经 290.1K，iot/MQTT 起来还要
  ~20K（`mqtt.create` +20.5K 那条还没改）→ 超过 307192。**瘦身是产品硬需求**，
  不是优化项。

### 6.2 非正常掉电/崩溃后的"坏水位"

- 同样 flash 内容，重启后常驻可能落在 264K（好）或 296K（坏，余 9–10K）。
- 坏水位下连 `W:MODE=manual` 都起不来（11KB / max 2048），形成"保存→复位→更差"
  的死亡螺旋。
- **只有断电重上电能回 264K**（固件没有重启命令；`W:BOOTMODE` 只存值）。
- 怀疑与 fskv/LFS 在非正常掉电后的恢复扫描有关 —— 已列入合宙问题清单。
- **12-02 又抓到一种更糟的形态：LFS 直接判定损坏并自动格式化**。开机日志：
  ```
  I/sfd.lfs sfd_lfs mount ret -84, exec auto-format
  ```
  `-84` 是 littlefs 的 `LFS_ERR_CORRUPT`。后果是**整片配置清零**（60 点没了、
  `mode=manual` 但 `poll 槽空`），必须重新导入 CSV。
  - 这是"配置丢失"，比"水位差"严重：现场掉电/死机一次，用户就得重配。
  - **如果 SN 已烧，也会一起被格式化掉** → 设备再也连不上 MQTT。SN 需要
    单独存一份（保留扇区 / 双备份），不能只放在 fskv 里。这条要进合宙问题清单。

### 6.3 现场可观测性差

- 设备只暴露一个 USB CDC（COM4, MI_06），**没有 DBG UART**，抓不到固件日志。
- 烧录只能人工（LuaTools + `build\lua_burn`）。

### 6.4 未验证的硬件链路

- 485 采集（P4）：无从站。
- 4G + MQTT（P5）：无 SIM（`csq:99`），SN 已烧 `VL20061117001`。

### 6.5 R:VAL 偶发 OOM（12-01，**未闭环，先挂在这里**）

- 现象：60 点保存成功、轮询 `running:true regs:60`、`R:CFG`/`R:REG` 都能读回 60 行，
  但点「读取实时值」**有时出 60 行、有时一行都没有**，设备回：
  ```
  RET:FAIL:handler error:not enough memory for buffer allocation
  ```
  这句**没有** `cmd.lua:行号` —— 是 C 层 `luaL_prepbuffsize` 抛的，说明死在
  `table.concat` / `json.encode` 那一步，不是死在"第 N 行编码失败"的 pcall 里。
- 根因：R:VAL 一次要跑 60 次 C 层 encode（每行一张临时表 + 一份编码缓冲）+
  每 512B 一次 `table.concat`，而 60 点 manual 档只剩 ~19.6K 余量；Lua 的增量 GC
  在这种 C 函数密集的循环里插不进手 → 跑到一半分配不出来。**"有时行有时不行"
  就是这个余量在 19.6K ↔ 29K 之间摆造成的**（同一份固件、同一套配置）。
- 已改（`7278177`）：行 JSON 直接拼串 + 拼一行发一行（不攒 512B、不 concat），
  峰值从"一张表"降到"一行 ≈ 100B"；余量 < 32KB 时先收一轮垃圾；nan/inf 回 null。
  契约不变（空缓存才回 `RET:VAL=[]`；拼不出来回 `RET:FAIL:VAL:<原因 池水位>`）。
- 复测（12-02，烧 `7278177`，无 SN、manual、60 点、轮询在跑）：
  **2/2 成功**（56.9s 和 87.3s 各一次，都回了 60 行、无 `RET:FAIL:VAL`）。
  但当时池余量只有 **17.1K（最低 15.4K）**，而一次 R:VAL 的临时串约 **11–12K**
  （60 行 × 行串 ~100B + 每行 3 个数字串 ~90B）→ **余量只剩 3–5K**。
  结论：从"经常失败"变成"能过"，但**没到可以结案的余量**，继续挂账。
  若仍偶发，下一档手段按代价排：
  1. 前端把「读取实时值」从手动点击改成**降频自动刷新**（当前是用户点一次发一次）；
  2. 把 `ts`/`dtype` 从应答里去掉（前端 `readVal` 只用 `name/addr/value/ts`，
     `dtype` 没人读）—— 每行省 ~28B，一次应答省 ~1.7KB 临时串；
  3. 常驻瘦身（见任务 2：合宙给的脚本占用数据）—— 这是根治方向。

---

## 7. 给合宙的问题清单（可直接复制）

> **背景**：Air780EP / LuatOS，Lua 脚本做 485 采集网关，寄存器表最多 60 点
> （每点 addr/count/dtype/name/alias，紧凑行存储约 5.4KB），manual 档周期轮询 +
> MQTT 上报。
>
> **现状**：`rtos.meminfo("lua")` 报 **307192** 总池。idle（60 行配置已在 flash）
> 常驻约 **264–272KB**，只剩 35–42KB。manual 档跑 60 点 **291144/307192（余 16KB）**
> 能正常轮询，但保存 60 点配置这一下（归一化 + fskv 分片落盘 + 起轮询）要约 17.6KB，
> 收尾 `max` 连续块掉到 0，紧接着一条普通 JSON 应答就分配失败，整个 VM 退出、
> USB CDC 重新枚举。
>
> **想请教 5 件事**：
>
> 1. **Lua 堆能不能调大？** `meminfo("lua")` 是 307192，而 `meminfo("sys")` 是
>    198K 只用 65K。这个 307192 是编译期固定（`luat_conf_bsp.h` 之类）吗？能不能
>    调到 400K/512K，或者把 sys 池的余量划给 Lua？需要重编 BSP 还是有配置项？
> 2. **非正常掉电/VM 崩溃后水位不稳定**：同样 flash 内容，重启后 Lua 常驻有时
>    264760、有时 296712（max 连续块 12288 → 2048），后者连 11KB 的操作都做不了。
>    是不是 fskv/LFS 在非正常掉电后要做恢复扫描、占住额外内存？有没有办法让它
>    稳定或显式释放？
> 3. **OOM 能不能只让一条命令失败？** 现在 `not enough memory` 发生在命令处理里
>    会打死整个 VM（硬复位）。有没有"分配失败返回 nil 而不是 raise"的开关/分配钩子，
>    或者推荐的 `pcall` + `collectgarbage` 兜底写法？
> 4. **MQTT 这一路的常驻怎么省？** `iot` 静态 require 了 `mqtt`/`mobile`/`socket`/
>    `lbsLoc2`/`mqttcfg`/`topo`/`pubsched`，约 40–55KB。`mobile` 不用时能卸载吗
>    （清 `package.loaded` 后 C 侧会释放吗）？`lbsLoc2` 有没有"按需加载不自动起
>    协程"的版本？
> 5. **60 点 manual + MQTT 的官方余量建议？** 我们实测 18.5KB 能跑、11KB 起不来。
>    另外 fskv 分段写（8 段 × 640B）有没有一次事务写多键的接口，能省掉每段一次
>    JSON 编码的峰值？

---

## 8. 下一步（按优先级）

1. **烧 `f3f6dc2` 的快照（`build\lua_burn`，源码 `da91bfb`），烧完拔插 USB 断电重上电。**
2. 跑验收：
   ```
   node tools\mem_scale_e2e.js --port COM4 --launch --sizes 60
   ```
   期望两行：
   ```
   [N=60] OK  rows=60  读回=60 ...
   [起轮询] OK  running=true regs=60  R:VAL=5/5
   ```
3. 前端手测：打开 → 485 页 → 导入 60 点 → 保存（**不应再出现**
   `RET:FAIL:CBEGIN:剩 …`）→ 切 manual → 首页看值 30 分钟不复位。
4. 若仍偏薄，按顺序考虑：
   - **A** 产品确认：无 SN / 无卡时 `iot` 是否可以不启动（省 ~17KB，直接换来 33KB 余量）；
   - **B** 合宙调大 Lua 池（根治）；
   - **C** 真机 485 + MQTT（需要从站和 SIM）。

---

## 9. 操作手册

### 9.1 烧录

```
1) powershell -ExecutionPolicy Bypass -File tools\prep_burn.ps1
2) LuaTools 烧录，脚本目录选 build\lua_burn\（不是 firmware\）
3) 烧完拔插 USB 断电重上电（必须，否则可能落在 296K 的坏水位）
```

`prep_burn` 会打印 `raw` 和 **LuaTools 工具口径**（每文件向上取整到 1K + 1K）。
**只看工具口径那一行**：脚本区上限 262144B，当前 244KB、余 12KB。

### 9.2 恢复设备到干净状态（验收后必做）

```
W:MODE=idle        # 清手动配置（会回 cleared:manual 配置+mqtt_manual）
R:INFO             # 确认 regs:0
```
然后关闭串口、结束所有 node/electron 进程。

### 9.3 直连串口探针

```
node %TEMP%\opencode\vkbox_serial.js --port COM4 --cmds "R:MEM" "@300" "R:INFO"
node %TEMP%\opencode\vkbox_serial.js --port COM4 --cfg 60        # 直接传 60 点（绕过前端）
```
（该脚本在临时目录，不是仓库文件；`@ms` 是等待毫秒。）

---

## 10. 文件地图（改这块先看这里）

| 文件 | 关键位置 |
|---|---|
| `firmware/svc/cmd.lua` | `lua_free()`、`commit_free_need()`、`up_denied_at`/`now_s()`、`W:CBEGIN` 水位闸、`W:CSHARD` 兼容路、`W:CFINISH` 提交 + 收尾 GC、`R:REG`（flash 读）、`R:VAL`（流式） |
| `firmware/cfg.lua` | `SHARD_ROWS`/`SHARD_MAX`、`shards_load`/`shards_save`、`normalize_poll`、`load_poll`/`load_pull` |
| `firmware/iot/iot.lua` | `net_ready()`、`try_connect()`、`task_main()`（含 `S.noready` 退避） |
| `firmware/data/collector.lua` | `push_data`（4 字段紧凑缓存）、`each_by_addr`、`clear_all` |
| `firmware/bus/poll.lua` | `_build_plan`、`apply_cfg`、`start`/`stop`、`needs_restart` |
| `firmware/svc/guard.lua` | `stall_of`、`sync_running`、`sweep` |
| `frontend/renderer/cfg.js` | `SHARD_LIMIT=640`、`writeCfgUp`（`S.cfgUp` 期间按住首页轮询）、`saveCfg` |
| `frontend/renderer/app.js` | `S.cfgUp`、`homeTimer`（5s，上行期间跳过） |
| `tools/mem_scale_e2e.js` | idle 导入 → 读回 → 切 manual 起轮询 → 连读 5 次 `R:VAL` |
| `tests/lua/test_cmd_cshard.lua` | ⑮ 水位不够、**⑮b 提交余量 + 闸不可绕过** |
| `tests/lua/test_cmd_reg.lua` | 第 0 条：`R:REG` **不许**拉 poll，但必须给出 60 行 |

---

## 11. 环境与已知坑

| 坑 | 说明 |
|---|---|
| 脚本区 256KB | 不是文件字节相加，是**每文件向上取整 1K + 1K**；只看工具口径 |
| 串口 | 只有 `COM4`（MI_06），115200；单条命令 rx 上限约 4096B |
| 中文编码 | PowerShell 管道输出中文会乱码；读写中文文件用 `[System.IO.File]::ReadAllText/WriteAllText` + UTF8 无 BOM；**Lua 5.1 遇 UTF-8 BOM 直接报错** |
| 模拟器 | staging 目录里 `svc/cmd.lua`、`sn/prov.lua` 必须把 `local UART_ID = uart.VUART_0` 改成 `local UART_ID = 31`；启动 `luatos-pc-64bit.exe . --webc=18923 --noexit` |
| 退出码 | 前端 0=全 PASS/SKIP、1=有 FAIL、2=环境问题 |
| 设备无重启命令 | `W:BOOTMODE` 只存值；坏水位只能拔插 USB |

---

## 附录：本轮真机黄金现场（11-27 / 11-28）

**11-27（`9226e9e`）—— 提交后被打死：**

```
W:CBEGIN=7,640      → RET:CBEGIN=OK max:2048 used:284152
W:CSHARD=1/7 … 7/7  → 每片 RET:CSHARD=i=OK
W:CFINISH=7,{…}     → RET:CFINISH=OK
R:MEM               → lua:301624/307192 max:0
R:MODE              → TIMEOUT
R:MEM               → PORT-CLOSED（设备复位）
```

**11-28（`61c0365`）—— idle 直接上传成功：**

```
R:MEM               → 272296/307192（idle，余 34.9K）
W:CBEGIN=7,640      → OK used:272976
W:CSHARD=1/7 … 7/7  → 全 OK
W:CFINISH=7,{…}     → OK
R:MEM               → 278552（提交 +5.6K）
W:MODE=manual       → OK
R:MODE              → poll.running=true regs=60 rounds 在涨
R:MEM               → 291144（余 16K，max 3072）
R:VAL × 12（约半分钟） → 全部正常，水位不动
（之后空闲十几分钟 → 设备自己复位 → 回落到 298064，余 9K）
```
