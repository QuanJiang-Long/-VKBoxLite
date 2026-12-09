//=====================================================================
// cfg.js - 485 配置 / 读实时值 / dirty 处理
//
// 从 app.js 拆出 (2g-2 refactor, 物理拆分不改逻辑)
// 依赖: 全局 S (state), el (Proxy), E(), sendCmd(), Protocol, fillOk(),
//       radioVal(), setRadio(), status(), toast(), guardUnsaved(),
//       askConfirm(), fmtTs(), toArr(), cfgPrefix() 在本文件内
//=====================================================================

// Step 2e: cfgPrefix() 跟 mqttPrefix 同逻辑, 485 段 + 寄存器表 (selBaud/
// inpRound/inpSlave/inpTimeout/paramTbody 等) 走 m/p 拆分
function cfgPrefix() {
  if (isManual(S.mode)) return 'm';
  if (isPlatform(S.mode)) return 'p';
  return '';
}

//   问题：通讯参数和参数列表改完后没有任何提示，用户切个页面/点下读取配置
//        就丢了，还以为是设备没存上。
//   做法：把表单 + 参数表归一化成快照，和上一次「干净」快照（读入/保存/拉取/
//        导入之后）比对。比给每个控件挂 input 监听可靠——漏挂一个就漏判；
//        也不怕回填过程误触发——回填完再取快照。
//---------------------------------------------------------------------
function cfgSnap(pre) {
  if (pre === undefined) pre = cfgPrefix();
  const tbody = E(pre, 'paramTbody');
  const rows = [];
  if (tbody.querySelectorAll) {
    tbody.querySelectorAll('tr').forEach(tr => {
      if (!tr.querySelector('.c-addr')) return;          // 空表提示行
      rows.push([
        tr.querySelector('.c-addr').value,
        tr.querySelector('.c-type').value,
        tr.querySelector('.c-count').value,
        tr.querySelector('.c-name').value,
        tr.querySelector('.c-alias').value
      ].join('|'));
    });
  }
  return JSON.stringify({
    b: E(pre, 'selBaud').value, db: radioVal('databits', pre), p: radioVal('parity', pre),
    sb: radioVal('stopbits', pre), sl: E(pre, 'inpSlave').value,
    iv: E(pre, 'inpRound').value, to: E(pre, 'inpTimeout').value, r: rows
  });
}

// 表单被程序改过（读配置 / 保存 / 拉取 / 导入）之后调用：当前状态记为干净
function snapClean(pre) { S.cfgSnap = cfgSnap(pre); console.log('[snapClean] 设置 cfgSnap 基线'); refreshCfgDirty(pre); }

function refreshCfgDirty(pre) {
  // cfgSnap 还是 null 说明从没读过配置，没有可比基线，不算脏
  if (pre === undefined) pre = cfgPrefix();
  const d = S.cfgSnap !== null && cfgSnap(pre) !== S.cfgSnap;
  console.log('[refreshCfgDirty] cfgSnap:', S.cfgSnap !== null ? '已设置' : 'null', '当前快照:', cfgSnap(pre).substring(0, 50), 'dirty:', d);
  if (d === S.cfgDirty) return;
  const wasDirty = S.cfgDirty;
  S.cfgDirty = d;
  el.btnSaveCfg.textContent = d ? '保存配置 *' : '保存配置';
  el.btnSaveCfg.classList.toggle('dirty', d);
  // Step 2p: manual tab 的 mBtnSaveCfg 也加 dirty 切换
  // 平台档没保存按钮 (pBtnSaveCfg 已注释, 平台档只读), 不切
  if (el.mBtnSaveCfg) {
    el.mBtnSaveCfg.textContent = d ? '保存配置 *' : '保存配置';
    el.mBtnSaveCfg.classList.toggle('dirty', d);
  }
  if (d) status('有未保存的更改，点「保存配置」生效', false);
  // 由脏变干净时要清掉 status —— 程序填表 (readCfg/readCfgSilent/
  // pullCfg 内的 fillFormFromPlatform) 会先填成"脏"再 snapClean, 不清就
  // 让 status bar 一直挂着那条提示, 看着像用户改了东西其实没改
  else if (wasDirty && el.stMsg && el.stMsg.textContent === '有未保存的更改，点「保存配置」生效') {
    el.stMsg.textContent = '';
    el.stMsg.className = '';
  }
}

// 会整份覆盖表单的动作（读配置/拉取/应用推断/导入/读 MQTT）之前调用。
//   what = "485"/"MQTT"，btn = 建议点的保存按钮名，clear = 用户确认后作废对应基线
// 为什么要 clear：表单马上要被设备值覆盖，旧基线没意义了；不清的话
// fillMqHome 还会按旧基线认为"用户改过"而拒绝覆盖，导致该刷新的不刷新。
// 用自绘弹窗，不用原生 confirm()——原生模态框会抢窗口激活
async function guardUnsaved(dirty, what, btn, clear) {
  if (!dirty) return true;
  const ok = await askConfirm(
    what + ' 配置有未保存的更改，继续会丢失这些改动。\n建议先点「' + btn + '」。确定继续？',
    '有未保存的更改');
  if (ok && clear) { clear(); refreshCfgDirty(); refreshMqDirty(); }
  return ok;
}

//=====================================================================
// 485 poll 配置读 / 写
//=====================================================================
// quiet=true 跳过「有未保存更改」确认（调用方已经问过了，或刚连上串口没有基线）
// 配置来源提示条。拉取档下 R:CFG 返回的是平台那份（ds_pull），而保存也写
// 同一个槽（W:CFG 按模式选槽，见 cmd.lua），所以这里是"所见即所存"，
// 只是要提醒平台下次下发会盖掉本地改动。不说明白的话用户以为自己在改一份
// 独立的副本，平台一推发现改动没了
// sniff 也走这个 hint: 颜色更冷, 文案"线程没真跳人动的"
//
// 三档: pull (拉取档下 ds_pull 已下发), default (拉取档下 ds_pull 还是默认,
// 平台没推过, 不填表单等推), sniff
function renderCfgSrcHint(slot) {
  if (!el.cfgSrcHint) return;
  const h = el.cfgSrcHint;
  if (slot === 'pull') {
    h.hidden = false;
    h.textContent = '当前显示的是平台下发的配置（ds_pull）；平台下次下发（config.apply）会覆盖本地改动 ——本页只读';
    h.style.color = '#b06a00';
  } else if (slot === 'default') {
    h.hidden = false;
    h.textContent = '等待平台下发配置 ——本页只读';
    h.style.color = '#999';
  } else if (slot === 'sniff') {
    h.hidden = false;
    h.textContent = 'sniff 旁听模式 —— 配置由设备自动识别, 本页只读';
    h.style.color = '#888';
  } else {
    h.hidden = true;
    h.textContent = '';
  }
}

// pollpull / sniff 把 #sp-s1 整个面板锁住: input readonly, select/radio
// disabled, 「保存配置」/「新增寄存器」/每行「删除」全藏,「读取配置」
// 留着让他主动查 ds_pull 内容. 只有 poll（手动配置）档是编辑档.
// cfgSrcHint 也按 mode 给提示文案, 让用户一眼看出"这块不给你动".
// 锁档下 snapClean() 抹掉「保存配置 *"」橙色提示, 跟用户调
// "锁上了, 别惦记着保存" 一致
//
// pollpull 下的 cfgSrcHint 要看 S.cfgSrc 决定显示"等待"还是"已拉取",
// 但 setFormLocked 是 renderMode 5s 轮询调, 此时 S.cfgSrc 可能还没被
// readCfgSilent 设过. 这里看到 cfgSrcHint 已经是某种状态就不动, 让
// readCfgSilent 自己负责更新
function setFormLocked(locked) {
  const pane = $('sp-s1');
  if (!pane) return;
  pane.querySelectorAll('input, select, textarea').forEach(e => {
    // <select> 没有 readonly 属性 (HTML 规范), 只认 disabled. input/textarea 是 readonly
    // 之前 select 设 readOnly=true 是无效操作, dtype 下拉仍可点, 用户能偷偷改
    if (e.tagName === 'SELECT' || e.type === 'radio') e.disabled = locked;
    else e.readOnly = locked;
    e.classList.toggle('ro', locked);
  });
  const edit = !locked;
  if (el.btnSaveCfg) el.btnSaveCfg.style.display = edit ? '' : 'none';
  if (el.btnAddReg) el.btnAddReg.style.display = edit ? '' : 'none';
  pane.querySelectorAll('.btn-del').forEach(b => { b.style.display = edit ? '' : 'none'; });
  if (locked) snapClean();
  // pollpull 下若 cfgSrcHint 已显示 (readCfgSilent 跑过), 不动它; 否则
  // 给个 'default' 兜底(等待平台下发), 不让 hint 整轮不出现
  if (locked && isPlatform(S.mode) && el.cfgSrcHint && el.cfgSrcHint.hidden) {
    renderCfgSrcHint('default');
  } else if (locked && S.mode === 'sniff' && el.cfgSrcHint && el.cfgSrcHint.hidden) {
    renderCfgSrcHint('sniff');
  } else if (!locked) {
    renderCfgSrcHint(null);
  }
}

async function readCfg(quiet) {
  // 2026-12-09: platform 档设备侧【不加载命令层】(69KB 让给平台链路, 否则
  //   mqtt.create 拿不到连续块连不上平台) → R:CFG 必然失败。手动点按钮时
  //   说清原因, 静默调用(quiet)直接跳过, 不刷无意义的红字。
  if (isPlatform(S.mode)) {
    if (!quiet) {
      status('platform 档不读本机配置表（内存留给平台链路），配置以平台下发为准', false);
      toast('platform 档读不到本机配置表');
    }
    return;
  }
  // 取消 S.mode 守卫: waitPullDone/pollpull 自动刷新都要走这条路径填表单
  // (平台 push 后也要用, 见 renderPushBanner). 「读取配置」按钮本身在
  // pollpull 档下保留 (让用户主动查 ds_pull), sniff/idle 档下隐藏,
  // 没必要按模式再拦
  if (!quiet && !await guardUnsaved(S.cfgDirty, '485', '保存配置', () => { S.cfgSnap = null; })) return;
  // Step 2e: 用 E(pre, ...) 写当前 tab 内的 485 段 + 寄存器表
  const pre = cfgPrefix();
  try {
    const rc = await sendCmd(Protocol.Enc.cfg(), 'CFG');
    const payload = rc.data;
    const c = (payload && payload.cfg) ? payload.cfg : payload;
    // 设备端按运行模式选槽: poll->ds_poll, pollpull->ds_pull
    renderCfgSrcHint(payload && payload.slot);
    if (c && typeof c === 'object') {
      S.cfg = c;
      // 正在编辑的表单项不能抢：用户可能在从站地址/间隔/超时里打字，
      // 读配置应答一到就把字冲掉，表现为"输入框改不动"。
      if (fillOk(E(pre, 'selBaud'))) E(pre, 'selBaud').value = String(c.baud || 9600);
      setRadio('databits', String(c.databits || 8), pre);
      setRadio('parity', String(c.parity != null ? c.parity : 0), pre);
      setRadio('stopbits', String(c.stopbits || 1), pre);
      // "485方向控制GPIO" 输入框已按需求移除。GPIO8 方向控制由设备端
      // 脚本固定处理（core/config.lua 的 UART_485_PIN），前端不再暴露。
      if (fillOk(E(pre, 'inpRound'))) E(pre, 'inpRound').value = c.interval_ms || 3000;
      if (fillOk(E(pre, 'inpSlave'))) E(pre, 'inpSlave').value = c.slave || 1;
      if (fillOk(E(pre, 'inpTimeout'))) E(pre, 'inpTimeout').value = (c.timeout_ms == null) ? '' : c.timeout_ms;
      // V1-1 修复 (2026-11-06): R:CFG 返回的 cfg.regs 是配置（点表定义），
      // R:REG 返回的是当前值（轮询未读时为空）。优先用 cfg.regs 填充 S.regs
      if (c.regs && Array.isArray(c.regs)) {
        S.regs = c.regs;
      }
      // 首次进 pollpull 时 ds_pull 还是空的, R:CFG 会回 src='default',
      // 这条提示只对用户主动点「读取配置」有意义; 自动路径
      // (waitPullDone / renderPushBanner) 走 silent, 不弹, 否则切档就被
      // 一条「还没保存」的 toast 误导, 以为配置没生效
      if (payload && payload.src === 'default' && !quiet) {
        toast('设备尚未保存过配置，当前为默认值');
      }
    }
    const rr = await sendCmd(Protocol.Enc.reg(), 'REG');
    // V1-1 修复 (2026-11-06): R:REG 是寄存器当前值，轮询未读时为空 {}。
    // 只有当 R:REG 有实际数据时才覆盖 S.regs（避免清空已从 cfg.regs 填好的点表）
    const d = rr.data;
    if (Array.isArray(d) && d.length > 0) {
      S.regs = d;
    } else if (d && typeof d === 'object' && Object.keys(d).length > 0) {
      S.regs = toArr(d);
    }
    // 无论 R:REG 是否为空，只要 S.regs 有内容就渲染
    if (S.regs && S.regs.length > 0) {
      renderRegTable(pre);
      status('配置已读取：' + S.regs.length + ' 个寄存器', true);
    } else {
      renderRegTable(pre);
      status('配置已读取', true);
    }
    snapClean(pre);                    // 读完了，当前表单就是干净基线
  } catch (e) {
    status('读取配置失败：' + e.message, false);
    toast('读取配置失败：' + e.message);
  }
}

// pollpull 自动刷新用: 静默读 R:CFG + R:REG 填表单, 不弹 toast/status,
// 不动「未保存」标记 (snapClean 让填完是基线). 失败也静默, 不打扰横幅.
// 失败原因最可能是设备正忙或串口被占, 下一次 5s 刷新会再试
//
// src='default' 特例: ds_pull 是出厂默认, 平台还没下发. 不填, 避免切档
// 立刻点 poll tab 看到假数据; 改显示「等待平台下发…」, 等真正配置到达
// (走 renderPushBanner 路径) 再填
async function readCfgSilent() {
  const pre = cfgPrefix();   // Step 2e
  try {
    const rc = await sendCmd(Protocol.Enc.cfg(), 'CFG', 3000);
    const payload = rc.data;
    S.cfgSrc = payload && payload.src || null;
    const c = (payload && payload.cfg) ? payload.cfg : payload;
    // 27-fix: 之前 src='default' 时早 return, 不读 REG, 导致设备配置为空时
    //   切 manual tab / s1 sub-tab 看到的还是上次的缓存点表, 必须手动
    //   点「读取配置」才会刷新. 改成和 readCfg 行为对齐: 继续读 REG,
    //   静默路径不再早 return, 但仍不弹 toast (避免自动路径刷屏)
    if (c && typeof c === 'object') {
      S.cfg = c;
      if (fillOk(E(pre, 'selBaud'))) E(pre, 'selBaud').value = String(c.baud || 9600);
      setRadio('databits', String(c.databits || 8), pre);
      setRadio('parity', String(c.parity != null ? c.parity : 0), pre);
      setRadio('stopbits', String(c.stopbits || 1), pre);
      if (fillOk(E(pre, 'inpRound'))) E(pre, 'inpRound').value = c.interval_ms || 3000;
      if (fillOk(E(pre, 'inpSlave'))) E(pre, 'inpSlave').value = c.slave || 1;
      if (fillOk(E(pre, 'inpTimeout'))) E(pre, 'inpTimeout').value = (c.timeout_ms == null) ? '' : c.timeout_ms;
      // V1-1 修复 (2026-11-06): 用 R:CFG 的 regs 填充 S.regs，而不是 R:REG
      // R:REG 返回的是寄存器当前值（可能为空），R:CFG.cfg.regs 才是寄存器配置
      if (c.regs && Array.isArray(c.regs)) {
        S.regs = c.regs;
      }
    }
    // src hint 还是要根据 src 渲染, 但不再据此 early return
    renderCfgSrcHint(S.cfgSrc || 'pull');
    const rr = await sendCmd(Protocol.Enc.reg(), 'REG', 3000);
    // 设备端 regs 为空时回 {} (Lua 空表编码成对象而非数组),
    // 不能只判 Array.isArray, 否则空配置时 renderRegTable 不会被调用,
    // 参数表停留在上一次的内容/占位行上
    const d = rr.data;
    // V1-1 修复：只在 R:REG 有数据时更新 S.regs，否则保留 R:CFG 的 regs
    if (Array.isArray(d) && d.length > 0) {
      S.regs = d;
    } else if (d && typeof d === 'object' && Object.keys(d).length > 0) {
      S.regs = toArr(d);
    }
    renderRegTable(pre);
    snapClean(pre);
  } catch (e) { /* 静默: 失败不打扰, 下次再试 */ }
}

// 平台档的「重新上报」。
// ⚠️ 2026-12: 新协议 $vkbox/v1 没有"拉取握手"了 —— 设备一连上就发
//   config.report + node.register, 平台按需下发 config.apply, 设备收到后
//   自己落盘 + 软重启。所以这个按钮不是"拉配置", 而是:
//     ① 让设备重新上报一次(W:PULLCFG → iot.pull_start → request_report),
//        平台收到新的 report 才会再发一份 config.apply;
//     ② 把当前链路/版本状态读回来, 让用户知道"到底连上没有、平台推没推"。
async function pullCfg() {
  if (S.pullBusy) return;
  // 平台档的链路只在 platform 档起; 手动档连的是用户自己的 broker,
  //   这条链路根本不存在, 点了只会白等 —— 按模式拦。
  if (!isPlatform(S.mode)) {
    const msg = '「重新上报」只在「platform（平台）」模式下可用，请先切换运行模式';
    status(msg, false);
    toast(msg);
    return;
  }
  S.pullBusy = true;
  const btn = el.btnPullCfg;
  const oldText = btn ? btn.textContent : '';
  if (btn) { btn.textContent = '上报中…'; btn.disabled = true; }
  const restore = () => {
    S.pullBusy = false;
    if (btn) { btn.textContent = oldText; }
    syncPullCfgBtn();
  };
  try {
    // 没绑定就上报不出去(链路的 host/凭据全在 vb_bind 里), 先说清楚
    const br = await sendCmd(Protocol.Enc.readBind(), 'BIND', 5000);
    const bd = (br && br.data) || {};
    if (!bd.paired) {
      status('设备还没绑定平台：先在「平台绑定」面板写入凭据，再上报', false);
      toast('未绑定平台，无法上报');
      return;
    }
    await sendCmd(Protocol.Enc.pullCfg(), 'PULLCFG', 8000);
    // 只等链路连上(最多 25s), 不等"配置已下发" —— 下发是平台侧的异步动作,
    //   设备收到后会自动落盘并重启, 前端在这里干等没有意义。
    let d = null;
    const t0 = Date.now();
    while (Date.now() - t0 < 25000) {
      const r = await sendCmd(Protocol.Enc.pullCfgStat(), 'PULLCFG', 5000);
      d = (r && r.data) || d;
      if (d && d.state && d.state !== 'connecting') break;
      await new Promise(res => setTimeout(res, 1000));
    }
    const conn = !!(d && d.state === 'done');
    const tip = conn
      ? '已向平台重新上报；等待下发（平台下发后设备自动落盘并重启轮询）'
      : '还没连上平台：' + ((d && d.msg) || '请检查绑定凭据与网络');
    status(tip, conn);
    toast(conn ? '已上报，等待平台下发' : tip);
    await readBind();
  } catch (e) {
    status('上报失败：' + e.message, false);
    toast('上报失败：' + e.message);
  } finally {
    restore();
  }
}

//=====================================================================
// 平台绑定 ($vkbox/v1, 2026-12)
//=====================================================================
// 平台档的 MQTT 凭据不走 W:MQTT —— 那份是【手动档用户自己的 broker】。
// 平台这一份是配对工具(claim/prepare/activate)签发的: bindingId + clientId +
// 用户名 + 32 位密钥 + 节点号。设备只认这份(存 fskv 的 vb_bind)。
//
// 这里只做"把凭据搬进设备"这一步:
//   粘贴 pair_*.json 全文 → 挑出需要的字段 → W:BIND → 设备存盘并重连。
// 配对本身(claim/prepare/activate)在 PC 侧跑 tools/pair_probe.js, 不在这里。
function pickBindFields(o) {
  const url = String(o.url || '');
  const host = o.host || (url ? (url.replace(/^[a-z]+:\/\//i, '').split('/')[0] || '') : '');
  return {
    host: host,
    port: o.port || 1883,
    ssl: !!(o.ssl === true || o.ssl === 1 || o.ssl === '1' || o.ssl === 'true'),
    clientId: o.clientId || o.client_id || '',
    username: o.username || o.user || '',
    password: o.password || o.secret || '',
    bindingId: o.bindingId || '',
    nodeKey: o.nodeKey || 'nk-1',
    credVer: o.credVer || o.credentialVersion || 1,
    nodeSn: o.nodeSn || o.sn || '',
    slave: o.slave || 1,
  };
}

function bindHint(msg) {
  if (el.pBindHint) el.pBindHint.textContent = msg;
}

// 平台绑定状态的一格。空值显示 '--'；bad=true 标红(未连接/落后/被拒/有失败)。
function bindRow(id, v, bad) {
  const e = document.getElementById(id);
  if (!e) return;
  e.textContent = (v === undefined || v === null || v === '') ? '--' : String(v);
  e.classList.toggle('bad', !!bad);
}

async function writeBind() {
  const raw = (el.pBindJson && el.pBindJson.value || '').trim();
  if (!raw) {
    toast('先粘贴绑定凭据');
    return;
  }
  let obj;
  try {
    obj = JSON.parse(raw);
  } catch (e) {
    toast('JSON 解析失败：' + e.message);
    return;
  }
  const b = pickBindFields(obj || {});
  const missing = ['host', 'clientId', 'username', 'password', 'bindingId']
    .filter(k => !b[k]);
  if (missing.length) {
    toast('凭据缺字段：' + missing.join('、'));
    bindHint('缺字段：' + missing.join('、'));
    return;
  }
  const btn = el.pBtnBind;
  const oldText = btn ? btn.textContent : '';
  if (btn) { btn.textContent = '写入中…'; btn.disabled = true; }
  try {
    const r = await sendCmd(Protocol.Enc.writeBind(b), 'BIND', 8000);
    if (r.ok) {
      bindHint('已绑定 ' + b.bindingId);
      status('绑定已写入设备（bindingId=' + b.bindingId + '）', true);
      toast('绑定已写入设备');
    } else {
      bindHint('写入失败');
      status('绑定写入失败：' + (r.raw || ''), false);
      toast('绑定写入失败');
    }
  } catch (e) {
    bindHint('写入失败：' + e.message);
    status('绑定写入失败：' + e.message, false);
    toast('绑定写入失败：' + e.message);
  } finally {
    if (btn) { btn.textContent = oldText; btn.disabled = false; }
  }
}

async function readBind() {
  try {
    const r = await sendCmd(Protocol.Enc.readBind(), 'BIND', 5000);
    const d = r.data || {};
    if (d.paired) {
      bindHint('已绑定 ' + (d.bindingId || '') + ' · ' + (d.host || '') + ':' + (d.port || ''));
      // ⚠️ 2026-12-04: 平台档的 topic 在 $vkbox/v1, 设备 R:BIND 一起报回来 ——
      //   老那套 /sys/thing/...(U1~U7/D1~D4)平台侧暂时用不了, 已摘掉。
      const t = d.topics || {};
      const lines = [];
      if (t.cmd) lines.push('订阅: ' + t.cmd);
      if (t.tele) lines.push('上报: ' + t.tele);
      if (t.result) lines.push('回执: ' + t.result);
      if (t.request) lines.push('请求: ' + t.request);
      if (t.resp) lines.push('应答: ' + t.resp);
      if (lines.length) {
        bindHint('已绑定 ' + (d.bindingId || '') + ' · ' + (d.host || '') + ':' + (d.port || '')
          + ' · ' + lines.join('  |  '));
      }
      // 2026-12-09: R:BIND 一直带着 $vkbox/v1 的同步状态(connected/subscribed/
      //   revision/appliedVersion/desired_version/last_rpc/applied/failed),
      //   以前前端全丢了, 现场只能看 bindingId 猜"平台认没认"。这里逐项显示。
      const appliedN = d.appliedVersion || 0;
      const desired = d.desired_version;
      const behind = !!desired && Number(desired) > Number(appliedN);
      bindRow('pBindNode', (d.nodeKey || '') + (d.nodeSn ? ' / ' + d.nodeSn : ''));
      bindRow('pBindCred', 'v' + (d.credVer || 1));
      bindRow('pBindLink', d.connected
        ? (d.subscribed ? '已连接 · 已订阅' : '已连接 · 未订阅')
        : '未连接', !d.connected);
      bindRow('pBindRev', d.revision || 0);
      bindRow('pBindVer', behind ? (appliedN + ' / 平台要 ' + desired) : String(appliedN), behind);
      bindRow('pBindRpc', d.last_rpc
        ? ((d.last_rpc + ' ' + (d.last_rpc_status || '') + ' ' + (d.last_rpc_code || '')).trim())
        : '', d.last_rpc_status === 'rejected');
      bindRow('pBindCnt', (d.applied || 0) + ' 成功 / ' + (d.failed || 0) + ' 失败', (d.failed || 0) > 0);
      status('设备' + (d.connected ? '已连上平台' : '已绑定但没连上平台')
        + '（' + (d.bindingId || '') + '）', !!d.connected);
    } else {
      bindHint('未绑定');
      ['pBindNode', 'pBindCred', 'pBindLink', 'pBindRev', 'pBindVer', 'pBindRpc', 'pBindCnt']
        .forEach(id => bindRow(id, ''));
      status('设备未绑定平台，请先写入绑定凭据', false);
    }
  } catch (e) {
    bindHint('查询失败：' + e.message);
  }
}

// 把平台拉回的配置填进表单。只填不存：W:CFG/W:MQTT 全由用户点保存触发
// Step 2f: 拆 m/p 分支, pre 由 pullCfg 传 cfgPrefix() 进来
function fillFormFromPlatform(d, pre) {
  if (pre === undefined) pre = cfgPrefix();
  const p = d.poll || {};
  if (p.baud) E(pre, 'selBaud').value = String(p.baud);
  if (p.databits) setRadio('databits', String(p.databits), pre);
  if (p.parity != null) setRadio('parity', String(p.parity), pre);
  if (p.stopbits) setRadio('stopbits', String(p.stopbits), pre);
  if (p.slave) E(pre, 'inpSlave').value = p.slave;
  if (p.regs) {
    S.regs = toArr(p.regs);
    renderRegTable(pre);
  }
  if (d.mqtt) {
    // MQTT 段里已无 topic：发布/订阅两档都是设备固定平台常量，界面不显示
  }
}

// 收集串口配置。返回 { ok, cfg } 或 { ok:false, err }
// 单选钮没选中时 parseInt('') = NaN，绝不能让 NaN/null 流到设备端
// （设备 normalize 会整条拒绝，用户只看到一句"保存失败"却不知道原因）
function collectCfg(pre) {
  if (pre === undefined) pre = cfgPrefix();
  const baud      = parseInt(E(pre, 'selBaud').value, 10);
  const databits  = parseInt(radioVal('databits', pre), 10);
  const parity    = parseInt(radioVal('parity', pre), 10);
  const stopbits  = parseInt(radioVal('stopbits', pre), 10);
  const slave     = parseInt(E(pre, 'inpSlave').value, 10);
  const interval  = parseInt(E(pre, 'inpRound').value, 10);
  const timeout   = E(pre, 'inpTimeout').value.trim();

  if (!baud || baud < 300 || baud > 921600) return { ok: false, err: '波特率越界(300~921600)' };
  if (databits !== 7 && databits !== 8)    return { ok: false, err: '数据位只能是 7 或 8' };
  if (parity !== 0 && parity !== 1 && parity !== 2) return { ok: false, err: '校验位未选择' };
  if (stopbits !== 1 && stopbits !== 2)    return { ok: false, err: '停止位只能是 1 或 2' };
  if (!slave || slave < 1 || slave > 247)  return { ok: false, err: '从机地址越界(1~247)' };
  if (!interval || interval < 200)         return { ok: false, err: '轮询间隔不能小于 200ms' };
  if (timeout !== '' && (isNaN(+timeout) || +timeout < 50 || +timeout > 500)) {
    return { ok: false, err: '响应超时越界(50~500ms)，或留空使用早返回模式' };
  }

  return {
    ok: true,
    cfg: {
      baud: baud,
      databits: databits,
      parity: parity,
      stopbits: stopbits,
      slave: slave,
      interval_ms: interval,
      // 留空 = 早返回模式（收到响应立刻走下一事务）
      timeout_ms: timeout === '' ? null : parseInt(timeout, 10),
      // im-2: 加 server 字段 (配置服务器url, 来自首页 fUrl 只读显示)
      //   让 JSON/CSV 导出能带出来, 跟导入时 applyParsedData 的 c.server 对齐
      server: el.fUrl.value.trim()
    }
  };
}

function collectRegs(pre) {
  if (pre === undefined) pre = cfgPrefix();
  const tbody = E(pre, 'paramTbody');
  const out = [];
  if (!tbody.querySelectorAll) return out;
  tbody.querySelectorAll('tr').forEach(tr => {
    // 空表提示行没有 .c-addr，必须先判空。
    // 少了这道判断，空表时点保存配置会在这里抛 TypeError，
    // 而 collectRegs 在 saveCfg 的 try 之外，异常直接冲出 onclick，
    // 界面不弹任何提示 -> 表现为"点了没反应"
    if (!tr.querySelector('.c-addr')) return;
    const addr = parseInt(tr.querySelector('.c-addr').value, 10);
    const dtype = tr.querySelector('.c-type').value;
    const name = tr.querySelector('.c-name').value.trim();
    const count = parseInt(tr.querySelector('.c-count').value, 10);
    // 参数名称：MQTT 的 name 字段。空串照样下发，设备端会退回用标识符
    // name 合法性由 badRegRow() 提前逐行校验，这里只做最基本的结构过滤
    const alias = tr.querySelector('.c-alias').value.trim();
    if (!isNaN(addr) && dtype && count > 0 && name) {
      out.push({ addr, count, name, alias, dtype });
    }
  });
  return out;
}

// 设备 cfgstore.normalize_* 的错误码 -> 人话。原样弹 bad name 之类用户看不懂
const CFG_ERR = {
  'bad addr': '寄存器地址越界(0~65535)',
  'bad count': '寄存器个数越界(1~125)',
  'bad dtype': '数据类型不合法',
  'bad name': '标识符为空/超16字符/含非法字符(只能字母数字下划线)',
  'bad byteOrder': '字节序不合法',
  'bad wordOrder': '字序不合法',
  'bad slave': '从机地址越界(1~247)',
  'bad interval': '轮询间隔过小',
  'too many regs': '寄存器个数超过上限',
  'too large': '配置过大',
  'bad host': 'MQTT 服务器地址不合法',
  'bad port': 'MQTT 端口越界(1~65535)',
  'bad interval_s': '上报周期越界',
  'bad qos': 'QoS 越界(0~2)',
  'bad boot_mode': '开机默认模式不合法',
  'not table': '配置格式错误'
};
function cfgErr(raw) {
  const s = String(raw || '');
  for (const k in CFG_ERR) if (s.indexOf(k) >= 0) return CFG_ERR[k];
  return s;
}

//=====================================================================
// 配置上行：W:CBEGIN 开场腾水 -> 整行 W:CFG，或者分片 W:CSHARD + W:CFINISH
//   (2026-11-13, 甲 + 乙。为什么必须分片、又为什么光分片不够, 见 protocol.js
//    的 cfgShard / cfgBegin 注释)
//=====================================================================
// 单行字节上限。判据不是"设备能不能存"，而是"设备能不能把这一行【拼出来】"
//   + "设备能不能把这一行【解出来】"：
//   现场轮询中只给得出 max:3072 的连续块，收 4072B 那一行就是在这里死的。
//   ⚠️ 11-13 下午同一台设备再量是 max:1024 —— 光靠切小赌不赢，所以多了
//   W:CBEGIN 这一步：先让设备把轮询停掉腾出连续块，再由它回报腾完还剩多大。
//   ⚠️ 11-26 真机再量：1200 的片在 93% 水位(285200/307192, max 6144)下
//   第 4/5 片就 OOM —— 不是拼行，是设备侧 json.decode 一片 12 行要的
//   临时表 + 字符串。片切到 640(和固件 SHARD_MAX 同宽)后每片 ~9 行，
//   60 点 = 7 片，解码峰值直接减半；片数上限 32 还远没到。
const SHARD_LIMIT = 640;
const SHARD_PREFIX = 16;      // 'W:CSHARD=99/99,' 按最坏位数算的行头
const SHARD_PIECES_MAX = 32;  // 和固件 UP_PIECES_MAX 同值，超了设备会直接拒收
const _utf8 = typeof TextEncoder === 'function' ? new TextEncoder() : null;
// 字节数按 UTF-8 算，不是字符串长度：一行寄存器名里全是中文，
//   s.length 会把 60 个汉字读成 60 字节，实际 180 字节 —— 切出来的片就会超
function byteLen(s) {
  if (!_utf8) return String(s).length * 3;   // 拿不到编码器时按最坏 3 字节/字算
  return _utf8.encode(s).length;
}

// 把 regs 切成"每片一整行 JSON 数组都不超过 SHARD_LIMIT"的若干段。
//   行是最小单位，不能把一行拆到两片里(设备按 JSON 数组解码)，所以装不下
//   就收口开新片，而不是切字节。返回的是行数组的数组。
function planShards(regs) {
  const budget = SHARD_LIMIT - SHARD_PREFIX - 2;   // 减掉 '[' 和 ']'
  const pieces = [];
  let cur = [], used = 0;
  for (const r of regs) {
    const sz = byteLen(JSON.stringify(r)) + 1;     // +1 = 逗号
    if (cur.length && used + sz > budget) { pieces.push(cur); cur = []; used = 0; }
    if (sz > budget) throw new Error('第 ' + (regs.indexOf(r) + 1) +
      ' 行自己就超过 ' + SHARD_LIMIT + ' 字节，设备接不住这么大一片');
    cur.push(r); used += sz;
  }
  if (cur.length) pieces.push(cur);
  if (pieces.length > SHARD_PIECES_MAX) {
    throw new Error('行数太多：要分 ' + pieces.length + ' 片，设备一次最多收 '
      + SHARD_PIECES_MAX + ' 片');
  }
  return pieces;
}

// 一条指令最多试几次。为什么只重试【同一片】：设备按片号记账，重发同一片
//   要么被认成重复到达(原样补一次 OK)，要么正好把上一轮没进去的那片补上。
//   两次重试足够盖住"应答在路上丢了"和"那一片被池子丢掉"这两种
// ⚠️ 只对【超时】重试。设备明确回 FAIL 时不能重发：那时会话/数据已经变了，
//   重发换来的是一条无关的错，把真正的原因整个盖掉 —— 2026-11-17 真机 60 点
//   保存实测:
//     CFINISH → RET:FAIL:CFG:分片5/5写入失败: fskv.set 拒写(共961B):
//               not enough memory for buffer allocation      ← 真原因: 池子不够
//     重发 1  → RET:FAIL:CFINISH:没有上传会话, 先发 W:CSHARD   ← 会话已被上一条清掉
//     重发 2  → 同上
//   用户最后看到的是"没有上传会话/收尾失败"，跟内存不足毫无关系，现场只会去
//   查线、查前端，永远查不到"设备内存不够"。
const SHARD_TRIES = 3;
function isTimeoutErr(e) {
  return String((e && e.message) || '').indexOf('应答超时') >= 0;
}
async function sendTry(line, cmd) {
  let last = null;
  for (let k = 0; k < SHARD_TRIES; k++) {
    try { return await sendCmd(line, cmd, 5000); }
    catch (e) {
      last = e;
      if (!isTimeoutErr(e)) throw e;      // 设备说不行就是不行，重发没有意义
    }
  }
  throw last;
}

// 放弃这次上传。设备那边要清两样东西：RAM 里的半份暂存 + 被开场停掉的轮询，
//   所以【每条失败路】都得叫一声，不能只管自己报错。
//   这句自己失败不当成错误往外抛：这时候串口可能已经断了，而设备侧还有一条
//   "静默 60 秒自己把轮询捡回来"的兜底，别把真原因(那一片为什么没过)盖掉。
async function abortUpload() {
  try { await sendCmd(Protocol.Enc.cfgAbort(), 'CSABORT', 3000); } catch (e) {}
}

// 开场：让设备把接收窗口腾出来。n=后面要发的行数(整行那条路就是 1)，
//   maxLine=后面每一条【整行】的字节上限，设备照着它试分配。
//   ⚠️ 每次保存都发，小配置也发：从 60 行删到 12 行时那份 W:CFG 是一整行
//   ~1.1KB，撞的还是轮询中那堵 max:1024 的墙。
async function openUpload(n, maxLine) {
  try {
    return await sendCmd(Protocol.Enc.cfgBegin(n, maxLine), 'CBEGIN', 5000);
  } catch (e) {
    // 超时和"设备明确回了 FAIL"是两件事，分开说：前者几乎只有一个原因 ——
    //   固件里还没有 W:CBEGIN(设备和前端要一起更新)，后者是设备看了水位说的实话
    if (String(e.message || '').indexOf('应答超时') >= 0) {
      throw new Error('设备不认 W:CBEGIN 这条指令(固件太旧，和本前端不配套，先烧本仓库快照)');
    }
    throw new Error('设备腾不出接收窗口：' + e.message);
  }
}

// 上行一份配置。返回 'plain'(整行 W:CFG 一条搞定) 或 'shard'(走了分片)。
//   失败一律 throw，消息里带着"死在第几片"——现场要区分【设备拒收】和
//   【某一片根本没送到】，这两件事的处理方式不一样
async function writeCfgUp(cfg, regs) {
  // 整场上行期间把首页轮询按住(见 app.js 里 S.cfgUp 的说明)
  S.cfgUp = true;
  try {
    return await writeCfgUpInner(cfg, regs);
  } finally {
    S.cfgUp = false;
  }
}

async function writeCfgUpInner(cfg, regs) {
  const whole = Protocol.Enc.writeCfg(Object.assign({}, cfg, { regs: regs }));
  const wholeSize = byteLen(whole);
  if (wholeSize <= SHARD_LIMIT) {
    await openUpload(1, wholeSize);
    status('设备已腾出接收窗口，写入中…', false);
    try {
      await sendCmd(whole, 'CFG', 5000);
    } catch (e) {
      await abortUpload();
      throw e;
    }
    return 'plain';
  }
  const pieces = planShards(regs);
  const n = pieces.length;
  await openUpload(n, SHARD_LIMIT);
  status('设备已腾出接收窗口，分片上传…', false);
  for (let i = 1; i <= n; i++) {
    try {
      await sendTry(Protocol.Enc.cfgShard(i, n, pieces[i - 1]), 'CSHARD');
    } catch (e) {
      // 会话留在设备里是半份暂存(它不会写进 flash)，明确放弃再报错，
      //   免得下一次保存的第 1 片之前先撞上一条"顺序不对"；轮询也顺手还回去
      await abortUpload();
      throw new Error('第 ' + i + '/' + n + ' 片没有送达：' + e.message);
    }
    status('分片上传 ' + i + '/' + n + ' 片…', false);
  }
  const fields = Object.assign({}, cfg);
  delete fields.regs;              // regs 已经在暂存里，收尾只带其余字段
  try {
    await sendTry(Protocol.Enc.cfgFinish(n, fields), 'CFINISH');
  } catch (e) {
    await abortUpload();
    throw new Error('收尾失败：' + e.message);
  }
  return 'shard';
}

async function saveCfg() {
  // 兜底：前置校验任何意外都必须留下痕迹。否则异常会直接冲出 onclick，
  // 界面不弹 toast 也不改 status，用户看到的就是"点了没反应"
  const pre = cfgPrefix();  // Step 2e: 用当前 tab 内的 485 + 寄存器表
  try {
    const c = collectCfg(pre);
    if (!c.ok) { toast(c.err); status('配置无效：' + c.err, false); return; }
    const cfg = c.cfg;
    const bad = badRegRow(pre);
    if (bad) { toast(bad); status('配置无效：' + bad, false); return; }
    const regs = collectRegs(pre);
    if (regs.length === 0) { toast('参数列表为空，请先添加寄存器'); return; }
    // 设备端硬上限: firmware/core/config.lua 的 MAX_REGS = 128(按【行】算,
    //   一行可以带多个地址)。以前这里不查, 表一旦超了要等整轮上传跑完才从
    //   设备回来一句 "too many regs" —— 白等串口, 用户还以为是上传坏了。
    if (regs.length > 128) {
      const msg = '寄存器表有 ' + regs.length + ' 行，超过设备上限 128 行（请拆成多台或合并地址）';
      toast(msg); status('配置无效：' + msg, false); return;
    }
    // 标识符重复拦在这一步(不给确认)。设备端的数据点【按标识符当键】存
    // (firmware/data/collector.lua 的 dataCache[alias])，两个点同名 = 只有一格，
    // 后采到的顶掉先采到的：R:VAL 少一个点、前端两行显示同一个值、U4 只上报一个。
    // 老判断写成 addr+name 双键，"addr 不同但同名"的两行正好漏过 ——
    // 2026-11-12 现场那张 52 行表(addr=39/40 都叫 A41、A40 缺号)就是这么进的设备，
    // 一路 RET:CFG=OK，值全是 0 才没露馅。
    const dupTbody = E(pre, 'paramTbody');
    if (dupTbody.querySelectorAll) {
      const nameRows = {};
      dupTbody.querySelectorAll('tr').forEach((tr, i) => {
        if (!tr.querySelector('.c-addr')) return;            // 空表提示行
        const inp = tr.querySelector('.c-name');
        const nm = inp.value.trim();
        (nameRows[nm] = nameRows[nm] || []).push({ n: i + 1, inp });
      });
      const dups = Object.keys(nameRows).filter(nm => nameRows[nm].length > 1);
      if (dups.length) {
        // 把重复的格子涂红：光在状态栏报一次，用户回头还是不知道改哪一行
        dups.forEach(nm => nameRows[nm].forEach(r => {
          r.inp.style.borderColor = '#e74c3c';
          r.inp.title = '标识符 "' + nm + '" 被 ' + nameRows[nm].length + ' 行共用';
        }));
        const msg = '标识符重复：' + dups.map(nm => '"' + nm + '"(' +
          nameRows[nm].map(r => '第 ' + r.n + ' 行').join('、') + ')').join('；') +
          ' —— 同名点位在设备端会互相顶掉，改完再保存';
        toast(msg); status('配置无效：' + msg, false); return;
      }
    }
    // 32/64 位类型：寄存器个数必须是宽度的整数倍
    const W = { uint32: 2, int32: 2, float32: 2, uint64: 4, int64: 4, float64: 4 };
    for (const r of regs) {
      const w = W[r.dtype] || 1;
      if (r.count % w !== 0) {
        toast('「' + (r.name || r.addr) + '」' + r.dtype + ' 占 ' + w + ' 个寄存器，个数需为 ' + w + ' 的整数倍');
        return;
      }
    }
    try {
      cfg.regs = regs;
      // 整行超过设备接得下的尺寸时自动改走分片上传(见上面 writeCfgUp)。
      //   提交路径是设备里同一条，所以校验错误、成功应答 RET:CFG=OK 这些
      //   全都和以前一模一样 —— 变的只是"这几 KB 怎么送到设备"
      await writeCfgUp(cfg, regs);
      S.cfg = cfg; S.regs = regs;
      snapClean(pre);                  // 保存成功 = 表单和设备一致，清掉「未保存」标记
      // ⚠️ 2026-12-07: 设备保存后会自动【软重启】一次(用户定的方向) ——
      //   应答已经拿到, 但 1.5s 后串口就没了, 这时候发指令只会超时。
      //   所以这里不能马上 readMode(): 先等设备回来, 再回读状态。
      status('配置已保存，设备正在软重启（约 15 秒）…', true);
      toast('保存成功，设备重启中');
      await waitDeviceBack();
      await readMode();
      // ⚠️ 2026-12(设备端口径): 落盘成功那一刻, svc/apply.lua 的 reboot_now
      //   会把 boot_mode 对齐到【当前运行档】—— "跟随"只发生在保存这一刻,
      //   单纯切档 W:MODE 不写 boot_mode。所以保存后必须回读开机档:
      //   · 用户之前在开机下拉里改过但没保存(dirty): 那份选择已被设备覆盖,
      //     先把 dirty 清掉再读, 否则 readBootMode 的"脏不同步"保护会让界面
      //     一直显示一个已经失效的选择。
      //   · 结果要明说, 不能让用户以为"运行 A / 开机 B"还成立。
      const bootWasDirty = !!S.bootDirty;
      S.bootDirty = false;
      await readBootMode();
      const bmLabel = MODE_LABEL[S.bootMode] || S.bootMode || '--';
      status('配置已保存并重启完成；开机默认模式已跟随当前档 = ' + bmLabel
        + (bootWasDirty ? '（你之前未保存的开机档选择已被设备覆盖）' : ''), true);
    } catch (e) {
      const msg = cfgErr(e.message);
      // 保存失败 = 设备那份一个字没动 (cfg.lua 的 kv_set 写不进去就早返回,
      //   poll 也不重启), 面板上这版还挂着「未保存」标记。这句话必须说清,
      //   否则用户以为"我填的这 60 行设备里也有", 接下来查的是"为什么采不到数"
      //   —— 2026-11-10 现场就是在这上面绕了一圈。
      // 顺手把设备【当前生效的点位数】读出来贴在后面: R:MODE 只读状态,
      //   不碰表单(碰表单的是 R:CFG, 那条会覆盖你正打着字的东西)
      await readMode();
      const live = S.modeStat && S.modeStat.poll && S.modeStat.poll.regs;
      const tail = (typeof live === 'number')
        ? '；设备仍是原来那份配置（当前生效 ' + live + ' 点）'
        : '；设备仍是原来那份配置';
      status('保存失败：' + msg + tail, false);
      toast('保存失败：' + msg + tail);
    }
  } catch (e) {
    status('保存失败：' + e.message, false);
    toast('保存失败：' + e.message);
  }
}

// 逐行检查参数表，返回第一条不合法的人类可读原因（全部合法返回 null）。
// 比 collectRegs 静默丢弃更好：能说清是第几行、缺什么
function badRegRow(pre) {
  if (pre === undefined) pre = cfgPrefix();
  const tbody = E(pre, 'paramTbody');
  if (!tbody.querySelectorAll) return null;
  const rows = tbody.querySelectorAll('tr');
  for (let i = 0; i < rows.length; i++) {
    const tr = rows[i];
    if (!tr.querySelector('.c-addr')) continue;      // 空表提示行
    const addr = parseInt(tr.querySelector('.c-addr').value, 10);
    const dtype = tr.querySelector('.c-type').value;
    const name = tr.querySelector('.c-name').value.trim();
    const count = parseInt(tr.querySelector('.c-count').value, 10);
    const n = i + 1;
    if (isNaN(addr) || addr < 0 || addr > 65535) return '第 ' + n + ' 行：寄存器地址越界(0~65535)';
    if (!dtype) return '第 ' + n + ' 行：未选择数据类型';
    if (!count || count < 1 || count > 125) return '第 ' + n + ' 行：寄存器个数越界(1~125)';
    if (!name) return '第 ' + n + ' 行：标识符不能为空';
    if (name.length > 16) return '第 ' + n + ' 行：标识符超 16 字符';
    if (!/^\w+$/.test(name)) return '第 ' + n + ' 行：标识符只能含字母、数字、下划线';
    const w = ({ uint32: 2, int32: 2, float32: 2, uint64: 4, int64: 4, float64: 4 })[dtype] || 1;
    if (count % w !== 0) return '第 ' + n + ' 行：' + dtype + ' 占 ' + w + ' 个寄存器，个数需为 ' + w + ' 的整数倍';
  }
  return null;
}

//---------------------------------------------------------------------
// 实时值
//---------------------------------------------------------------------
async function readVal() {
  try {
    const r = await sendCmd(Protocol.Enc.val(), 'VAL', 4000);
    const list = toArr(r.data);
    const byName = {}, byAddr = {};
    list.forEach(it => {
      if (it.name) byName[it.name] = it;
      if (it.addr != null) byAddr[String(it.addr)] = it;
    });
    let hit = 0, total = 0;
    // Step 2p: 改用 E(pre, 'paramTbody') 走档位取 tbody, 跟 cfgSnap 一致
    // 之前走 el.paramTbody (= tabPoll 的), manual tab 读了会显示"参数列表为空"
    // 因为手动档的寄存器行都在 mParamTbody 里, 不在 tabPoll 的 paramTbody
    const valTbody = E(cfgPrefix(), 'paramTbody');
    valTbody.querySelectorAll('tr').forEach(tr => {
      // 空表提示行没有这些 class，必须先判空。
      // 少了这道判断，占位行会让 querySelector(...).value 抛 TypeError，
      // 被下面的 catch 吞成一句英文 "Cannot read properties of null"
      if (!tr.querySelector('.c-addr')) return;
      total++;
      const name = tr.querySelector('.c-name').value.trim();
      const addr = parseInt(tr.querySelector('.c-addr').value, 10);
      const type = tr.querySelector('.c-type').value;
      const count = parseInt(tr.querySelector('.c-count').value, 10) || 1;
      const cell = tr.querySelector('.c-val');
      const tsCell = tr.querySelector('.c-ts');
      const it = (name && byName[name]) || byAddr[String(addr)];
      if (tsCell) tsCell.value = '';
      if (it) {
        hit++;
        // 设备已解好的值优先；只有给了原始 regs 时才前端重解(固定 BE)
        if (it.regs && Array.isArray(it.regs)) {
          const vals = Protocol.decodeValues(it.regs, type, count);
          cell.value = vals.map(Protocol.fmt).join(', ');
        } else if (it.value !== undefined && it.value !== null) {
          cell.value = Protocol.fmt(it.value);
        } else if (it.hex) {
          cell.value = it.hex;      // 读失败时至少看到原始字节
        } else {
          cell.value = '';
        }
        if (tsCell) tsCell.value = fmtTs(it.ts);
      } else {
        cell.value = '';
      }
    });
    if (total === 0) {
      status('参数列表为空，请先添加寄存器', false);
      toast('参数列表为空，请先添加寄存器');
    } else if (hit === 0 && list.length === 0) {
      status('暂无数据：设备可能未进入轮询模式', false);
      toast('没有读到数据，请先在「运行模式」页进入轮询模式');
    } else {
      status('实时值已刷新（' + hit + '/' + total + ' 点有值）', true);
    }
  } catch (e) {
    status('读取实时值失败：' + cfgErr(e.message), false);
    toast('读取实时值失败：' + cfgErr(e.message));
  }
}
