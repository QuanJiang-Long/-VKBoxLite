//=====================================================================
// protocol.js - 设备通讯协议编解码（浏览器/Electron 通用）
// 设备协议：一行一条指令 -> RET:xxx 应答，\r\n 结尾
// 与 lua/svc/vcom.lua 注册的指令一一对应
//=====================================================================
(function (global) {

  // ---------- 编码：前端 -> 设备 ----------
  // 与 lua/svc/vcom.lua 的 reg_cmds() 一一对应
  // ⚠️ 设备成功应答一律带 key（RET:CFG=OK），前端按 cmd 匹配
  const Enc = {
    // 读设备信息（SN/IMEI/ICCID/信号/版本/项目/服务器/波特率/从机/寄存器数）
    info: () => 'R:INFO',
    // 读 SN 状态。前端不用，但【产线烧写软件的回读校验通道】，删了会卡住上锁，
    // 保留以维持与设备端指令集一一对应。详见 lua/sn/prov.lua 的警告注释
    sn: () => 'R:SN',
    // 读芯片身份（产线指令，imei/uid/sn/state/lock 一行拿全）
    id: () => 'R:ID',

    // ---- 模式控制 ----
    mode:     ()     => 'R:MODE',                       // 读模式+状态
    setMode:  (m)    => 'W:MODE=' + m,                  // idle/poll/sniff (stop=idle 别名)
    bootMode: (m)    => m ? 'W:BOOTMODE=' + m : 'R:BOOTMODE',  // 空字符串 = 读
    readBootMode: () => 'R:BOOTMODE',                   // 读 boot_mode

    // ---- 485 配置 ----
    cfg:        ()     => 'R:CFG',                      // 读 poll 配置
    writeCfg:   (obj)  => 'W:CFG=' + JSON.stringify(obj),

    // ---- 配置分片上传 (2026-11-13, 甲) ----
    // ⚠️ 为什么要有这一组: 轮询跑起来之后设备只切得出 ~3KB 的连续块(现场
    // R:MEM = max:3072 fail:4096), 而 60 行那份 W:CFG 是【一整行 4072B】,
    // prov 把它并成一行时就要那么大的块 —— 于是在还没解析之前整条被丢掉
    // (E/user.prov rx lost: concat fail, drop 4072B)。同一个开机里 max 塌了
    // 不再回来(清配置 + W:GC 两轮仍是 3072), 只有重启才恢复, 所以"第一次保存
    // 能成、之后怎么存都失败"是结构性的。
    // 这里只把【传输】切片: 每片是一小段寄存器行的 JSON, 设备在 RAM 里按序攒
    // 成行表, W:CFINISH 时交回和 W:CFG 【同一条】提交流程 —— 存储格式、校验、
    // 起轮询的规矩一个字没变。前端只在整行超过阈值时才走这条路, 小改动仍然
    // 直接发 W:CFG。好处: 上传中断时 flash 里那份老配置完好无损(暂存只在 RAM)
    // ⚠️ 上面"清多少水都不解决问题"那句是 11-13 上午的话, 当天下午就被推翻了:
    //   片切到 1200B 之后第二次保存【还是】进不来(轮询中 max:1024, 一片 1177B
    //   在拼行之前就被丢掉), 而切一次 idle 就把 max 从 1024 带回 6144 —— 水在
    //   【轮询自己在用的表】里, GC 收不到, 停轮询才还得出来。所以发片之前要先
    //   发 cfgBegin 让设备把水腾出来, 腾不出来的话它当场就说, 不用一片片撞。
    //   ⇒ cfgBegin 和上面这一组分片指令是配套的一套；老固件不认 cfgBegin
    //   (不匹配任何已注册命令, 一个字节都不回)，前端只能等到超时。
    cfgBegin:   (n, maxLine) => 'W:CBEGIN=' + n + ',' + maxLine,
    cfgShard:   (i, n, rows) => 'W:CSHARD=' + i + '/' + n + ',' + JSON.stringify(rows),
    cfgFinish:  (n, obj)     => 'W:CFINISH=' + n + ',' + JSON.stringify(obj),
    cfgAbort:   ()           => 'W:CSABORT',

    // ---- 寄存器表 ----
    // ⚠️ 只有 R:REG 没有 W:REG：前端「保存配置」把 regs 并进 W:CFG 一起发
    // (app.js: cfg.regs = regs -> writeCfg)，单独写寄存器表的指令零调用已删
    reg: () => 'R:REG',

    // ---- 数据 ----
    val:  () => 'R:VAL',                    // 实时值快照
    stat: () => 'R:STAT',                   // 全量运行状态

    // ---- 平台配置拉取 ----
    pullCfg:     ()  => 'W:PULLCFG',        // 发起拉取（立即应答 started）
    pullCfgStat: ()  => 'R:PULLCFG',        // 查拉取状态
    // 38-fix: 清空 ds_pull (仅平台档的配置). 切 manual/sniff 走人时如果
    //   勾选 "清空平台拉取配置" 会发这条, 让设备端只擦 ds_pull (ds_poll /
    //   mqtt 凭证都不动). 不要发空字符串 / 多次, 设备端有"正在拉取"守卫
    clrPull:     ()  => 'W:CLRPULL',

    // 2026-11: 清空 ds_poll (仅手动档的配置). 切 platform/sniff 走人时如果
    //   勾选 "清空手动配置" 会发这条, 让设备端只擦 ds_poll
    clrPoll:     ()  => 'W:CLRPOLL',

    // 2026-11: 清空 ds_infer (sniff 推断表持久化槽). 切 manual/platform 时如果
    //   勾选 "清空推断表" 会发这条, 让设备端只擦 ds_infer
    clrInfer:    ()  => 'W:CLRINFER',

    // ---- MQTT ----
    mqtt:    ()   => 'R:MQTT',
    writeMqtt: (o) => 'W:MQTT=' + JSON.stringify(o),
    // 只重连、不动配置：设备侧等价于 iot.kick()（销毁 client 后按 backoff=1 立刻重连）
    mqttReconnect: () => 'W:MQTTRC',
    report:  ()   => 'R:REPORT',

    // ---- sniff 结果 ----
    frames:  (n)  => 'R:FRAMES' + (n ? '=' + n : ''),   // 最近解译帧
    // 12-fix-9: 推断表【分页】。off = 起始行号(0 起), n = 本页行数。
    //   整表应答在 64 个地址时是 8158 字节的 JSON, 峰值连续块需求 8158,
    //   现场 Lua 堆 95.8% 时直接 "alloc 8147 failed" → json encode out of
    //   memory → RET:INFER={} → 系统池见底 → 整机卡死。分页后一次最多
    //   32 行(约 4KB), 前端按页取、显示页码。
    infer:   (off, n) => 'R:INFER' + (off != null ? '=' + off + ',' + (n || 32) : ''),
    autoDetect: () => 'R:AUTODETECT',                    // 识别 baud/parity（只用于本次 sniff 会话）
    // 12-fix-6: 推断表订阅开关。打开后设备每发现一个新地址就主动推
    // 一整张表过来(RET:INFER_PUSH=), 前端不用手动点刷新。
    // 只在 sniff 面板打开时开、关面板就关 —— 没人看的时候设备一个字节都不发。
    inferWatch: (on) => 'W:INFERWATCH=' + (on ? '1' : '0'),

    // ---- 平台绑定 ($vkbox/v1, 2026-12) ----
    // 平台档的连接凭据不再走 W:MQTT: 那份是"用户自己的 broker"(手动档)。
    // 平台那一份由配对工具签发, 用 W:BIND 写进设备 fskv(vb_bind),
    // 设备只认这一份 —— 两套凭证互不覆盖, 切档不清手动档的密码。
    writeBind: (o) => 'W:BIND=' + JSON.stringify(o),
    readBind:  ()  => 'R:BIND',

    // ---- sniff 别名表 (2026-10) ----
    // 用户在推断表里给 reg<addr> 起的 id/name。存设备 fskv(ds_alias),
    // 生效范围: sniff 档的 U2 拓扑属性 id/name + U4 数据项 id/name,
    // 即平台上显示的就是用户起的名字
    aliasRead:  ()   => 'R:SALIAS',
    aliasWrite: (o) => 'W:SALIAS=' + JSON.stringify(o),   // {key,id,name}; id/name 都空 = 删这条
  };

  // ---------- 解码：设备 -> 前端 ----------
  // 返回 { cmd, ok, data, raw }
  function decode(line) {
    const raw = String(line || '').trim();
    if (!raw) return null;
    if (!raw.startsWith('RET:')) {
      return { cmd: null, ok: false, data: null, raw, unknown: true };
    }
    const body = raw.slice(4);
    // 先按 = 切；没有 = 时按第一个 : 切（覆盖 RET:FAIL:原因 形式）
    let key, val;
    const eq = body.indexOf('=');
    const co = body.indexOf(':');
    if (eq >= 0 && (co < 0 || eq < co)) {
      key = body.slice(0, eq);
      val = body.slice(eq + 1);
    } else if (co >= 0) {
      key = body.slice(0, co);
      val = body.slice(co + 1);
    } else {
      key = body;
      val = '';
    }
    // FAIL 形式：key=FAIL, val=子命令:原因
    if (key === 'FAIL') {
      const c = val.indexOf(':');
      if (c >= 0) return { cmd: val.slice(0, c), ok: false, data: val.slice(c + 1), raw };
      return { cmd: null, ok: false, data: val, raw };
    }
    const ok = true;
    // 尝试解析 JSON 负载
    let data = val;
    if (val && (val[0] === '{' || val[0] === '[')) {
      try { data = JSON.parse(val); } catch (e) { data = val; }
    }
    // R:INFO 风格 k:v;k:v
    if (typeof data === 'string' && data.indexOf(';') >= 0 && data.indexOf(':') >= 0) {
      const kv = {};
      data.split(';').forEach(pair => {
        const i = pair.indexOf(':');
        if (i > 0) kv[pair.slice(0, i)] = pair.slice(i + 1);
      });
      if (Object.keys(kv).length > 0) data = kv;
    }
    return { cmd: key, ok, data, raw };
  }

  // ---------- 寄存器值按数据类型解码 ----------
  // 与 lua/bus/mbus.lua 的 parse_value 完全一致（固定大端）
  // regs: number[]（原始 16 位寄存器值，来自 R:VAL 的 value 或帧的 values）
  // type: uint16/int16/uint32/int32/float32/uint64/int64/float64
  const TYPE_WIDTH = {
    uint16: 1, int16: 1,
    uint32: 2, int32: 2, float32: 2,
    uint64: 4, int64: 4, float64: 4
  };

  function decodeValues(regs, type, count) {
    const out = [];
    if (!Array.isArray(regs)) return out;
    const width = TYPE_WIDTH[type] || 1;
    for (let i = 0; i + width <= regs.length && out.length < count; i += width) {
      // 切成字节（每寄存器 2 字节，大端）
      const b = [];
      for (let w = 0; w < width; w++) {
        const r = regs[i + w] & 0xFFFF;
        b.push(Math.floor(r / 256), r % 256);
      }
      out.push(decodeBytes(b, type));
    }
    return out;
  }

  function decodeBytes(b, type) {
    const width = TYPE_WIDTH[type] || 1;
    if (width === 1) {
      const raw = b[0] * 256 + b[1];
      return type === 'int16' ? toInt16(raw) : raw;
    }
    if (width === 2) {
      if (type === 'float32') {
        const dv = new DataView(new ArrayBuffer(4));
        for (let i = 0; i < 4; i++) dv.setUint8(i, b[i]);
        const f = dv.getFloat32(0, false);
        return Number.isFinite(f) ? f : null;
      }
      let u32 = 0;
      for (let i = 0; i < 4; i++) u32 = u32 * 256 + b[i];
      if (type === 'int32') return u32 >= 2147483648 ? u32 - 4294967296 : u32;
      return u32;
    }
    if (type === 'float64') {
      const dv = new DataView(new ArrayBuffer(8));
      for (let i = 0; i < 8; i++) dv.setUint8(i, b[i]);
      const f = dv.getFloat64(0, false);
      return Number.isFinite(f) ? f : null;
    }
    // uint64 / int64: JS number 精度上限 2^53，用 BigInt 精确算。
    // 能安全表示成 number 的返回 number，超出的返回字符串（保精度）
    if (typeof BigInt === 'function') {
      let v = 0n;
      for (let i = 0; i < 8; i++) v = (v << 8n) | BigInt(b[i] & 0xFF);
      if (type === 'int64' && v >= 0x8000000000000000n) v -= 0x10000000000000000n;
      const SAFE = 9007199254740991n;                 // 2^53 - 1
      if (v <= SAFE && v >= -SAFE) return Number(v);
      return v.toString();
    }
    // BigInt 不可用（极老环境）的退化路径
    let hi = 0, lo = 0;
    for (let i = 0; i < 4; i++) hi = hi * 256 + b[i];
    for (let i = 4; i < 8; i++) lo = lo * 256 + b[i];
    let u53 = hi * 4294967296 + lo;                   // hi 占高 32 位
    if (type === 'int64' && hi >= 2147483648) u53 = u53 - 18446744073709551616;
    return u53;
  }

  function toInt16(u) { return u >= 0x8000 ? u - 0x10000 : u; }

  // ---------- 值 -> 显示文本 ----------
  function fmt(v) {
    if (v === null || v === undefined) return '';
    if (typeof v === 'number') {
      return Number.isInteger(v) ? String(v) : v.toFixed(3).replace(/\.?0+$/, '');
    }
    return String(v);
  }

  global.Protocol = { Enc, decode, decodeValues, fmt };
})(typeof window !== 'undefined' ? window : globalThis);
