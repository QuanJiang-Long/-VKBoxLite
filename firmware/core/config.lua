local M = {}

-- 485 串口
M.BAUD = 9600
-- RS485 硬件常量(UART id / DE 引脚)
--   原先只写在 bus/mbus.lua 里, main.lua 为了拿一个 DE_PIN 就在开机
--   require 整个 bus/mbus(CRC 表 + 编解码, 约 12KB 堆)。platform/manual
--   档从头到尾不直接调 mbus(只有 bus/poll、bus/mon 用), 白背 12KB 正是
--   60 点配置落不下来时最缺的连续块。常量搬到 core/config 后,
--   mbus 只在真正起轮询/嗅探时才被 require。
M.MBUS_UART_ID = 1
M.MBUS_DE_PIN = 8
M.DATABITS = 8
M.STOPBITS = 1
M.PARITY = 0

-- 轮询
M.SLAVE_ADDR = 1
M.POLL_INTERVAL_MS = 5000
M.TIMEOUT_MS = 500
M.REG_DEFAULT = {}
M.MAX_REGS = 128

-- 16-fix-1: DE_PIN 由内核 485 自动控制, 这个配置项不再需要
--   历史: 14-fix 加这个是为了测 hold 加长能否修好, 验证失败
--   15-fix 改成 uart.wait485, 这个配置位作废
--   16-fix-1 干脆改用内核 485 (uart.setup 第 8 参), 完全不需要手动 hold
-- M.DE_HOLD_MS = 0  -- 16-fix-1 注释掉, 改用内核 485 替代

-- 看门狗与监控
M.WDT_TIMEOUT = 9000
M.WDT_FEED_MS = 3000
M.MONITOR_MS = 10000
M.STALL_LIMIT_S = 120
-- Lua 池保险丝: 剩余空间低于这个字节数, 心跳里先完整回收一轮再打日志。
--   定 32KB ≈ 池子(307192)的 10%。为什么这个数不能照抄 iot 里那句
--   "count > 200KB 就回收": collectgarbage("count") 比池子真实用量少报约 1/3,
--   200KB 换算成池用量是 266KB, 也就是剩 41KB —— 量级刚好, 但判据必须用
--   rtos.meminfo("lua") 的真实字节, 否则在 count 少报的那一段里永不触发。
--   代价: 完整回收有毫秒级停顿, 只在快满时才做, 且每 MONITOR_MS 最多一次。
M.GC_FUSE_FREE = 32768
-- 采集任务卡死(120 秒心跳没喂上)就自动重启设备:
--   现场设备要无人值守, 卡死后的"报日志等人来"不如直接自愈。
--   普通网络抖动/串口偶发失败不会误触 —— 判据是 guard.alive() 心跳停喂
--   超过 STALL_LIMIT_S, 只在实际循环卡住时才可能发生(2026-10 用户确认)
M.AUTO_REBOOT = true

-- dtype 启发式打分的先验量级带 (只影响 sniff 自动猜型的打分, 不动已判型/手配):
--   float32 解读值 |v| 落在 [FLOAT_MIN, FLOAT_MAX] 才给值域满分 —— 工业表计
--   读数(温度/4-20mA/kPa/累计量)基本都在这个带里; 带外(7e-6 / 1e30 这种)
--   多半是"整数字节被按浮点强行解读", 不得满分
--   uint32 解读值 > UINT32_SUSPECT 时大概率是 float32 字节被按整数误读(亿
--   级原始数), 边界分重罚到 ≤30, 防止它在连续性上滚雪球压过 float32
M.DTYPE_FLOAT_MIN = 1e-3
M.DTYPE_FLOAT_MAX = 1e7
M.DTYPE_INT32_SUSPECT = 1e7

-- VL+YYYYMMDD+NNN = 2+8+3 = 13, 上限 32 留扩展段(prefix 改长 / 加日期戳变体)
-- 改 SN_PREFIX 时同步改 SN_MIN_LEN (前缀 2 + 日期 8 + 流水 3)
M.SN_PREFIX = "VL"
M.SN_MIN_LEN = 13
M.SN_MAX_LEN = 32
M.SN_WARN_PERIOD_S = 600

-- MQTT
M.MQTT_INTERVAL_S = 180  -- V1-3 合宙: 120→180 (3min), 减少流量 6 倍
M.MQTT_MIN_S = 60        -- V1-3 合宙: 最小发布间隔 60s (原 PUB_MIN_MS=30s 架空 interval)
M.MQTT_QOS = 1
-- 18-fix: 决定必须先烧 SN 再连 MQTT, 删除 MQTT_ALLOW_NO_SN 配置项

-- 12-fix-4 (2026-10-28): 对外上报的最小发布间隔(毫秒)。用户拍板 30 秒。
--   为什么要有: 原来三类对外上报(U2 元数据/U2 拓扑/U4 数据)各写各的
--   due 判定, 其中两个"内容变了就发"的判据在 sniff 档下会被总线流量顶满
--   (U4 靠 S.dirty, U2 靠指纹里的 csq) → 每秒发一次 → 300KB 的堆被
--   碎片化 → 连 table.concat 拼 600 字节都失败(现场 2026-10-28 崩溃)。
--   详见 lua/README.md「统一上报调度」与 lua/iot/pubsched.lua。
M.PUB_MIN_MS = 30000

-- 平台配置拉取(W:PULLCFG)
M.PLATFORM_VENDOR = "VKBoxLite"
M.PLATFORM_MODEL = "VKBox-Lite"
M.PLATFORM_GET_TOPIC = "/sys/thing/gw/config/get/%s"
-- ⚠️ 没有 PLATFORM_POST_TOPIC：上报 topic 只有一个来源 —— 发布/订阅的成品
-- topic 全在 iot.lua 里由下面这几个常量拼。曾在这里重复定义过一份带 "-1"
-- 后缀的，全仓库零引用，留错的那个迟早有人照它改代码
-- U6 应用回执：msgId 必须与 D1 下发包里的一致，平台据此核销待下发登记
M.PLATFORM_REPLY_TOPIC = "/sys/thing/gw/config/reply/%s"
-- 另外几条固定 topic。原先存在 mqttcfg 里可配（前端 6 个 topic 输入框），
-- 按"代码精简"要求删除配置项后改为写死常量：改动概率极低，每配一条就要在
-- 前端、mqttcfg.normalize、build_subs、effective 里各留一份逻辑。
-- 平台文档明确这些 topic 三路同（sniff/platform/manual 完全一样），可配只会
-- 让三个档画出不同的清单，平台那头对不上。
-- 发布/订阅两条（PUB_T/SUB_T）同理，已从配置项删除，见下面。
-- hello 是拉配置时的自述通道；func/pset/pget 是平台三类下行的订阅通道，
-- 少订一条平台那类下发就永远收不到且无报错。
M.PLATFORM_HELLO_TOPIC = "/sys/thing/gw/config/hello/%s"
-- U4 子设备数据上报: 带 -{n} 发到子设备名上。少了它, 平台认不出数据归属
-- 哪个子设备, 上报等于白发。{sn} 段是【网关 SN】, -{n} 是从机序号
M.PLATFORM_PUB_TOPIC = "/sys/thing/node/property/post/%s"
-- U2 拓扑上报: 带 nodes[] 向平台登记子设备(建档+绑定+物模型)。少了它,
-- U4 带 -{n} 的数据平台认不出归属哪个子设备, 上报等于白发
M.PLATFORM_INFO_TOPIC = "/sys/thing/gw/info/post/%s"
-- U3 网关自身资源(cpu/ram/uptime), 顶层节点不是子设备, 所以不带 -{n}
M.PLATFORM_RES_TOPIC = "/sys/thing/gw/property/post/%s"
-- U7 指令回执: D2/D3 执行完回复, 平台据此更新 FunctionLog。目标 SN 可能是
-- 子设备, 所以是 {targetSN} 而不是 {sn}
M.PLATFORM_FPOST_TOPIC = "/sys/thing/gw/function/post/%s"
-- U5 资源告警: 上升沿触发(ram>=85 / cpu>=90 / disk>=90), manual/idle 不发
M.PLATFORM_EVENT_TOPIC = "/sys/thing/gw/event/post/%s"
M.PLATFORM_FUNC_TOPIC = "/sys/thing/gw/service/invoke/%s"
-- D2-node 子设备级服务调用: {sn}-N 的 N 是【子设备序号】(与 U4 上报
-- PLATFORM_PUB_TOPIC 的 -{n} 同一序列: 从机地址升序 1..K; 不是 slave 地址)。
-- 通配 {sn}-+ 被 broker 拒 (Step3b 实证: 切 platform 断连), 所以按当前
-- 生效配置的从机台数【精确逐条订阅】, 见 iot.build_subs 的 node_invoke_topics。
-- 收到的 {sn}-N 报文处理与 gw 级同一套 (handle_downlink 只看 payload 形状,
-- claim_ok 对 -N 结尾天然放行), U7 回执仍发 /gw/function/post/{sn}
M.PLATFORM_FUNC_NODE_TOPIC = "/sys/thing/node/service/invoke/%s"
M.PLATFORM_PSET_TOPIC = "/sys/thing/gw/property/set/%s"
M.PLATFORM_PGET_TOPIC = "/sys/thing/gw/property/get/%s"
M.PULL_TIMEOUT_MS = 15000
-- 拉取前自动连 MQTT 的等待上限(设备可能刚上电, 网络还没就绪)
M.PULL_CONNECT_MS = 20000
-- U1 hello 重发周期(秒)。文档: "未拿到配置前每 30min 重发"。平台侧网关档案
-- 可能被重置/白名单到期, 设备侧无从得知 —— 只靠上电那一次 hello, 之后档案没了
-- 就永久失联, 且没有任何报错。平台收到 hello 会重推 ConfigSnapshot, 由
-- recv_push 落盘, 不需要动拉取状态机。
-- 只对 pollpull 档生效: sniff 档的 hello 发完就判完成(平台明确不推配置),
-- 没有"未拿到配置"这个状态, 重发只会让平台侧无意义地刷新档案
M.HELLO_RE_S = 1800
-- U1 hello 发送失败时的重发间隔(秒), 文档规定 1s/3s/9s。只重发这么几次:
-- 发送失败多半是连接刚被 refresh_subs 抽走, 下一轮就好了; 真连不上就该报出来,
-- 而不是无限重发把"平台连不上"藏起来
M.HELLO_BACKOFF_S = { 1, 3, 9 }
-- 平台 modbus.dataType -> 本框架 dtype。
-- 两套拼法都要收：doc 的 D1/U2 示例用 uint16/float，现网实测的运维平台用
-- ushort/long-ABCD。两套并存（实测 13:29 那次 Ua=long-ABCD、PT/CT=ushort，
-- 而 doc 示例是 uint16/float），只认一套就会把同样的配置丢掉一半。
-- int16/uint32/int32/float64/double/float32 是补齐的常见写法，doc 未举但别拒。
M.PULL_DTYPE = {
    ushort = "uint16", uint16 = "uint16",
    short = "int16", int16 = "int16",
    ulong = "uint32", uint32 = "uint32",
    long = "int32", int32 = "int32",
    float = "float32", float32 = "float32",
    double = "float64", float64 = "float64",
}
-- dataType 的字节序后缀白名单。本框架字节序/字序已从全链路删除、解码固定
-- 大端(即 ABCD)，所以只有 -ABCD 与裸类型能收；-CDAB/-BADC/-DCBA 一律拒收。
-- 按错字节序解出来的值看起来合理但是错的，比直接报错更难查。
M.PULL_ORDER_OK = { abcd = true }
-- 平台 parity -> 本框架 parity
M.PULL_PARITY = { none = 0, even = 1, odd = 2 }

-- 缓冲
M.FRAME_CACHE = 10
M.RING_SIZE = 12
M.WRITEQ_MAX = 8

-- sniff 通讯参数自动识别(R:AUTODETECT)
-- parity 外层、baud 内层: 8N1 占现场绝大多数, 先把 8N1 的 4 个 baud 扫完
-- 再碰 E/O, 常见 1~4s 命中(9600 排第一, 多数现场 1s 就中)。
-- databits/stopbits 固定 8/1 —— ModbusRTU 事实标准, 7 位/2 停止位极少见,
-- 为它们把候选翻 3 倍不划算。
-- ⚠️ baud 只列 1200~9600: Air780EP 的 UART 在这个区间之外不可用, 列了也是
-- 拿错参数去扫, 白等一轮超时。
-- ⚠️ 为什么 parity 不参与排列: CRC 按无校验位字节算, 校验位错=数据位错=CRC
-- 必败, 所以 parity 错时同一个 baud 一帧都解不出。但这也意味着无法从"解不出
-- 帧"区分 baud 错还是 parity 错, 不知道 baud 就没法只试 parity, 必须每个
-- parity 都重扫一遍 baud —— 所以是 3*7=21 个候选, 不是 7+2=9 个。
-- 原工程(VKBox_Lite(1)/485_monitor.lua)是 baud 候选 x 2s + 命中后强验证;
-- 这里 21 候选 x 1s, 最坏 21s。高 baud 切 baud 后等 200ms 让 BSP 从
-- "刚 setup" 状态恢复, 跟 poll 19200+ 修法同根因 (合宙 FAQ #32)
M.DETECT_BAUDS = { 9600, 19200, 38400, 115200, 4800, 2400, 1200 }
-- 每个候选的采样窗口。1s 是按 9600(最常见, 排第一)定的: 8 字节帧约 8ms,
-- 轮询周期内轻松攒够阈值。⚠️ 慢总线(1200/2400)在稀疏从机时 1 秒可能只收到
-- 0~1 帧而漏检 —— 真机测试若发现慢 baud 识别不出, 优先把这个值调到 2000,
-- 代价是最坏耗时 12s->24s
--
-- 12-fix-2 (2026-10-27): 2000 → 800。现场总线是外部主站每 ~500ms 轮询一次,
-- 800ms 窗口足够命中 1~2 帧; 真正的问题不是窗口长, 是 21 个候选 × 2s = 42s
-- 的总扫描时间 —— 奇校验排最后一层时, 4800 8O1 要等 ~52s 才认出来。
-- ⚠️ 慢总线(1200/2400) + 稀疏主站(>1s 一帧)可能 800ms 收不到帧而漏检,
--    真机再遇到"慢 baud 认不出"时把这个值调回 1500~2000。
M.DETECT_WIN_MS = 800
-- 进 sniff 到开始扫候选之间的固定等待 (原来硬编码 5000ms, 理由是
-- "142 设备 UART 从 poll 切到 sniff 可能错乱, 等它稳定再切 baud")。
-- 12-fix-2 (2026-10-27): 5000 → 2000。这段等待里什么都没干, 用户纯干等;
-- 2 秒足够 UART 稳定。
M.DETECT_SETTLE_MS = 2000
-- 拓扑重建 + 重发的节流 (12-fix-4, 2026-10-28 从 5s 改成 30s):
--   原来 5 秒, 但 sniff 档寄存器集一直在变 → 每 5 秒就重建一次(~14KB)
--   + 重发一次(平台收到 info/post 就重建模型 → 回推配置 → 我们再发),
--   这条 churn 是把 300KB 堆压碎的主因之一。
--   拓扑晚 30 秒被认出来完全无影响(它只是建档用的), 平台侧看到的
--   模型也只晚 30 秒。现在与 PUB_MIN_MS 对齐, 由 pubsched 统一管。
M.TOPO_REBUILD_MS = 30000
-- 判定"这个参数对了"所需的最小 CRC 合法帧数。取 2 是因为单帧有 ~1/65536
-- 概率碰巧 CRC 正确, 两帧同时碰巧的概率可以忽略
M.DETECT_HITS = 2

return M
