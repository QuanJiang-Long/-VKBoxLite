// tools/cfg_backup.js —— 读设备当前配置槽并存成文件(可原样写回)
//
// 为什么需要: W:BOOTMODE=platform 会清掉 ds_poll(手动档点表)。
//   验收流程要"开机直接进 platform"(命令层不加载 = 现场真实状态),
//   动之前先把手动档那份配置留底, 测完原样写回去。
//
// 用法:
//   node tools\cfg_backup.js save   -> 读 R:CFG, 存 .local/cfg_poll_backup.json
//   node tools\cfg_backup.js restore -> 读备份, W:CFG 写回
//   node tools\cfg_backup.js show   -> 打印备份内容
const path = require('path');
const fs = require('fs');
const { SerialPort } = require(path.join(__dirname, '..', 'frontend', 'node_modules', 'serialport'));

const PORT = process.env.VKBOX_PORT || 'COM4';
const BAUD = 115200;
const BACKUP = path.join(__dirname, '..', '.local', 'cfg_poll_backup.json');

function withPort(fn) {
  return new Promise((resolve, reject) => {
    const port = new SerialPort({ path: PORT, baudRate: BAUD, autoOpen: false });
    let buf = '';
    port.on('data', (d) => { buf += d.toString('utf8'); });
    port.on('error', reject);
    port.open((err) => {
      if (err) return reject(err);
      const send = (s) => new Promise((r) => {
        buf = '';
        port.write(s + '\r\n', () => setTimeout(r, 2500));
      });
      fn(send, () => buf)
        .then((v) => { try { port.close(); } catch (e) {} resolve(v); })
        .catch((e) => { try { port.close(); } catch (e) {} reject(e); });
    });
  });
}

function parseCfg(text) {
  const i = text.indexOf('RET:CFG=');
  if (i < 0) return null;
  const rest = text.slice(i + 'RET:CFG='.length);
  const end = rest.indexOf('\n');
  const line = end >= 0 ? rest.slice(0, end) : rest;
  try { return JSON.parse(line); } catch (e) { return null; }
}

(async () => {
  const mode = process.argv[2] || 'save';
  if (mode === 'show') {
    if (!fs.existsSync(BACKUP)) { console.log('没有备份:', BACKUP); process.exit(1); }
    console.log(fs.readFileSync(BACKUP, 'utf8'));
    return;
  }
  if (mode === 'save') {
    const out = await withPort(async (send, get) => {
      await send('R:CFG');
      return get();
    });
    const parsed = parseCfg(out);
    if (!parsed || !parsed.cfg) { console.log('解析失败, 原始:', out.slice(0, 200)); process.exit(1); }
    fs.mkdirSync(path.dirname(BACKUP), { recursive: true });
    fs.writeFileSync(BACKUP, JSON.stringify(parsed.cfg, null, 2));
    console.log('已备份', parsed.cfg.slot, '配置:', (parsed.cfg.regs || []).length, '点 ->', BACKUP);
    return;
  }
  if (mode === 'restore') {
    if (!fs.existsSync(BACKUP)) { console.log('没有备份:', BACKUP); process.exit(1); }
    const cfg = JSON.parse(fs.readFileSync(BACKUP, 'utf8'));
    const payload = 'W:CFG=' + JSON.stringify(cfg);
    const out = await withPort(async (send, get) => {
      await send(payload);
      return get();
    });
    console.log('写回结果:', out.trim().slice(0, 200));
    return;
  }
  console.log('用法: save | restore | show');
})().catch((e) => { console.error('失败:', e && e.message ? e.message : e); process.exit(1); });
