// tools/watch_mode.js —— 切档并盯着设备状态(看是不是重启了)
// 用法: node tools\watch_mode.js --port COM4 --mode platform [--secs 40] [--interval 2000]
const path = require('path');
const { SerialPort } = require(path.join(__dirname, '..', 'frontend', 'node_modules', 'serialport'));

const argv = process.argv.slice(2);
function arg(n, d) { const i = argv.indexOf('--' + n); return i >= 0 && i + 1 < argv.length ? argv[i + 1] : d; }
function flag(n) { return argv.includes('--' + n); }

const PORT = arg('port', 'COM4');
const MODE = arg('mode', 'platform');
const SECS = Number(arg('secs', '40'));
const IV = Number(arg('interval', '2000'));

const port = new SerialPort({ path: PORT, baudRate: 115200, autoOpen: false });
let buf = '';
const waiters = [];

port.on('data', (d) => {
  buf += d.toString('utf8');
  let i;
  while ((i = buf.indexOf('\n')) >= 0) {
    const line = buf.slice(0, i).replace(/\r$/, '');
    buf = buf.slice(i + 1);
    if (line) {
      console.log('<< ' + line);
      for (const w of waiters.slice()) {
        if (w.re.test(line)) { waiters.splice(waiters.indexOf(w), 1); w.res(line); }
      }
    }
  }
});
port.on('error', (e) => { console.error('[watch] 串口错误: ' + e.message); process.exit(1); });

function send(line) { console.log('>> ' + line); port.write(line + '\r\n'); }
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

function pick(line, key) {
  try {
    const j = JSON.parse(line.slice(line.indexOf('=') + 1));
    return key.split('.').reduce((o, k) => (o == null ? o : o[k]), j);
  } catch (e) { return undefined; }
}

(async () => {
  await new Promise((res, rej) => port.open(e => (e ? rej(e) : res())));
  console.log('[watch] ' + PORT + ' 已打开');

  send('R:STAT');
  let line = await expect(/RET:STAT=/, 5000);
  if (line) {
    console.log('  切档前: uptime=' + pick(line, 'guard.uptime') + 's lua_kb=' +
      (pick(line, 'mqtt.lua_kb') || '').toFixed(1) + 'KB mode=' + pick(line, 'mode.mode'));
  }

  send('W:MODE=' + MODE);
  line = await expect(/RET:(MODE=|FAIL:MODE:)/, 8000);
  console.log('  切档应答: ' + (line || '(无)'));

  const t0 = Date.now();
  let last = null;
  while (Date.now() - t0 < SECS * 1000) {
    await sleep(IV);
    send('R:STAT');
    line = await expect(/RET:STAT=/, 4000);
    if (!line) { console.log('  [' + Math.round((Date.now() - t0) / 1000) + 's] 无应答 (设备可能在重启)'); continue; }
    const up = pick(line, 'guard.uptime');
    const kb = pick(line, 'mqtt.lua_kb');
    const m = pick(line, 'mqtt');
    const bind = pick(line, 'mqtt');
    console.log('  [' + Math.round((Date.now() - t0) / 1000) + 's] uptime=' + up + 's lua_kb=' +
      (kb ? kb.toFixed(1) : '?') + 'KB want_run=' + pick(line, 'mqtt.want_run') +
      ' conn=' + pick(line, 'mqtt.connected') + ' backoff=' + pick(line, 'mqtt.backoff') +
      ' last_err=' + JSON.stringify(pick(line, 'mqtt.last_err')) +
      ' mode=' + pick(line, 'mode.mode'));
    last = up;
  }
  port.close(() => process.exit(0));
})().catch(e => { console.error('[watch] ' + e.message); process.exit(1); });
