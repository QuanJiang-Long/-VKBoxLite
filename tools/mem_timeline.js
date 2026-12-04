// tools/mem_timeline.js —— 触发一次重启, 然后高频盯 R:MEM, 看堆是怎么从开机到碎掉的
// 用法: node tools\mem_timeline.js --port COM4 --mode manual --secs 45
const path = require('path');
const { SerialPort } = require(path.join(__dirname, '..', 'frontend', 'node_modules', 'serialport'));

const argv = process.argv.slice(2);
function arg(n, d) { const i = argv.indexOf('--' + n); return i >= 0 && i + 1 < argv.length ? argv[i + 1] : d; }
const PORT = arg('port', 'COM4');
const SECS = Number(arg('secs', '45'));
const MODE = arg('mode', 'manual');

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
    if (line.startsWith('RET:MEM=')) {
      console.log(el() + 's ' + line.slice(8));
    } else if (line.startsWith('RET:MODE=') || line.startsWith('RET:FAIL')) {
      console.log(el() + 's ' + line.slice(0, 120));
    }
  }
});
port.on('error', (e) => { console.error('[mem] 串口错误: ' + e.message); process.exit(1); });

(async () => {
  await new Promise((res, rej) => port.open(e => (e ? rej(e) : res())));
  console.log('[mem] ' + PORT + ' 已打开; 先切 ' + MODE + ' 触发重启, 然后高频盯 R:MEM');
  port.write('W:MODE=' + MODE + '\r\n');
  const tick = setInterval(() => { port.write('R:MEM\r\n'); }, 700);
  setTimeout(() => { clearInterval(tick); port.close(() => process.exit(0)); }, SECS * 1000);
})().catch(e => { console.error('[mem] ' + e.message); process.exit(1); });
