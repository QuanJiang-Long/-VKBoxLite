// tools/try_platform_fresh.js —— 反复发 W:MODE=platform, 看设备重启后"池子还干净"时能不能进档
// 背景: 真机切 platform 档就死(R:MEM 显示池里 46K 空闲但最大连续块只有 12K,
//       MQTT client / 60 点配置都要 >12K 连续块 -> 申请失败 -> VM 退出 -> 重启)
// 用法: node tools\try_platform_fresh.js --port COM4 --secs 120
const path = require('path');
const { SerialPort } = require(path.join(__dirname, '..', 'frontend', 'node_modules', 'serialport'));

const argv = process.argv.slice(2);
function arg(n, d) { const i = argv.indexOf('--' + n); return i >= 0 && i + 1 < argv.length ? argv[i + 1] : d; }
const PORT = arg('port', 'COM4');
const SECS = Number(arg('secs', '120'));
const MODE = arg('mode', 'platform');

const port = new SerialPort({ path: PORT, baudRate: 115200, autoOpen: false });
let buf = '';
const t0 = Date.now();
const el = () => String(Math.round((Date.now() - t0) / 1000)).padStart(4, ' ');

port.on('data', (d) => {
  buf += d.toString('utf8');
  let i;
  while ((i = buf.indexOf('\n')) >= 0) {
    const line = buf.slice(0, i).replace(/\r$/, '');
    buf = buf.slice(i + 1);
    if (!line) continue;
    if (line.startsWith('RET:STAT=')) {
      const pick = (k) => {
        try {
          const j = JSON.parse(line.slice(line.indexOf('=') + 1));
          return k.split('.').reduce((o, kk) => (o == null ? o : o[kk]), j);
        } catch (e) { return '?'; }
      };
      console.log(el() + 's [STAT] uptime=' + pick('guard.uptime') + 's mode=' + pick('mode.mode') +
        ' lua_kb=' + (pick('mqtt.lua_kb') || '?') + ' conn=' + pick('mqtt.connected') +
        ' poll_running=' + pick('mode.poll.running') + ' regs=' + pick('mode.poll.regs'));
    } else {
      console.log(el() + 's ' + line.slice(0, 200));
    }
  }
});
port.on('error', (e) => { console.error('[try] 串口错误: ' + e.message); process.exit(1); });

(async () => {
  await new Promise((res, rej) => port.open(e => (e ? rej(e) : res())));
  console.log('[try] ' + PORT + ' 已打开, 每 3 秒发一次 W:MODE=' + MODE);
  const tick = setInterval(() => {
    console.log(el() + 's >> W:MODE=' + MODE);
    port.write('W:MODE=' + MODE + '\r\n');
  }, 3000);
  const stat = setInterval(() => {
    console.log(el() + 's >> R:STAT');
    port.write('R:STAT\r\n');
  }, 9000);
  setTimeout(() => { clearInterval(tick); clearInterval(stat); port.close(() => process.exit(0)); }, SECS * 1000);
})().catch(e => { console.error('[try] ' + e.message); process.exit(1); });
