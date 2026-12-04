// tools/e2e_platform.js —— platform 档一次跑完: 进档 -> 看连上了没 -> 看堆
// 用法: node tools\e2e_platform.js [--port COM4] [--secs 90]
// 判定: connected / applied / 堆余量(空闲 & 最大连续块)
const path = require('path');
const { SerialPort } = require(path.join(__dirname, '..', 'frontend', 'node_modules', 'serialport'));

const argv = process.argv.slice(2);
function arg(n, d) { const i = argv.indexOf('--' + n); return i >= 0 && i + 1 < argv.length ? argv[i + 1] : d; }
const PORT = arg('port', 'COM4');
const SECS = Number(arg('secs', '90'));

const port = new SerialPort({ path: PORT, baudRate: 115200, autoOpen: false });
let buf = '';
const waiters = [];
const t0 = Date.now();
const el = () => String(Math.round((Date.now() - t0) / 1000)).padStart(4, ' ');

port.on('data', (d) => {
  buf += d.toString('utf8');
  let i;
  while ((i = buf.indexOf('\n')) >= 0) {
    const line = buf.slice(0, i).replace(/\r$/, '');
    buf = buf.slice(i + 1);
    if (!line) continue;
    for (const w of waiters.slice()) {
      if (w.re.test(line)) { waiters.splice(waiters.indexOf(w), 1); w.res(line); }
    }
  }
});
port.on('error', (e) => { console.error('[e2e] 串口错误: ' + e.message); process.exit(1); });

function send(l) { port.write(l + '\r\n'); }
function expect(re, ms) {
  return new Promise((res) => {
    const w = { re, res };
    waiters.push(w);
    setTimeout(() => {
      const i = waiters.indexOf(w);
      if (i >= 0) { waiters.splice(i, 1); res(null); }
    }, ms);
  });
}
const sleep = (ms) => new Promise(r => setTimeout(r, ms));
function j(line) {
  try { return JSON.parse(line.slice(line.indexOf('=') + 1)); } catch (e) { return null; }
}
function pick(o, k) { return k.split('.').reduce((a, kk) => (a == null ? a : a[kk]), o); }

(async () => {
  await new Promise((res, rej) => port.open(e => (e ? rej(e) : res())));
  console.log('[e2e] ' + PORT + ' 已打开');

  console.log('[e2e] --- 切 platform 档 ---');
  send('W:MODE=platform');
  const mode = await expect(/RET:(MODE=|FAIL:MODE:)/, 10000);
  console.log('  ' + (mode || '(无应答 —— 设备可能正在重启)'));

  let connected = false, applied = 0, rev = 0, kb = 0, max = 0, free = 0, up = 0;
  for (let i = 0; i < SECS / 3; i++) {
    await sleep(3000);
    send('R:STAT');
    const line = await expect(/RET:STAT=/, 5000);
    if (!line) { console.log(el() + 's [STAT] 无应答(设备可能在重启)'); continue; }
    const s = j(line);
    if (!s) continue;
    up = pick(s, 'guard.uptime') || up;
    kb = pick(s, 'mqtt.lua_kb') || kb;
    connected = !!pick(s, 'mqtt.connected');
    applied = pick(s, 'mqtt.platform_applied') || applied;
    rev = pick(s, 'mqtt.platform_rev') || rev;
    console.log(el() + 's mode=' + pick(s, 'mode.mode') + ' uptime=' + up + 's lua=' +
      (kb || 0).toFixed(1) + 'KB conn=' + connected + ' applied=' + applied + ' rev=' + rev);
    if (connected && applied) break;
  }

  console.log('[e2e] --- R:MEM ---');
  send('R:MEM');
  const mem = await expect(/RET:MEM=/, 8000);
  console.log('  ' + (mem || '(无)'));
  if (mem) {
    const m = /lua:(\d+)\/(\d+)/.exec(mem);
    const mx = /max:(\d+)/.exec(mem);
    if (m) free = Number(m[2]) - Number(m[1]);
    if (mx) max = Number(mx[1]);
  }

  console.log('[e2e] --- R:BIND ---');
  send('R:BIND');
  const bind = await expect(/RET:BIND=/, 8000);
  console.log('  ' + (bind || '(无)'));

  console.log('');
  console.log('[e2e] 判定:');
  console.log('  连接平台: ' + (connected ? 'OK' : 'FAIL'));
  console.log('  已落盘配置: ' + (applied ? 'OK (appliedVersion=' + applied + ', revision=' + rev + ')' : '还没收到 config.apply'));
  console.log('  堆: 空闲 ' + free + ' 字节, 最大连续块 ' + max + ' 字节');
  port.close(() => process.exit(0));
})().catch(e => { console.error('[e2e] ' + e.message); process.exit(1); });
