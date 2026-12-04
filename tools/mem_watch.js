// tools/mem_watch.js —— 连续看池子的"最大连续块"怎么变(预留块被侵蚀的速度)
//
// 为什么需要: 预留块(downlink reserve)放掉之后, 池子里那块干净的大空间
//   会被运行时慢慢吃掉(遥测/状态/回执的字符串)。吃得多快, 决定预留块
//   要留多大 —— 留小了平台下发的 11KB 报文进不来, 留大了白白占着池子。
//
// 用法: node tools\mem_watch.js [--times 8] [--gap 8] [--port COM4]
const path = require('path');
const { SerialPort } = require(path.join(__dirname, '..', 'frontend', 'node_modules', 'serialport'));

const args = process.argv.slice(2);
function opt(n, d) { const i = args.indexOf('--' + n); return i >= 0 && args[i + 1] ? args[i + 1] : d; }
const TIMES = parseInt(opt('times', '8'), 10);
const GAP = parseInt(opt('gap', '8'), 10);
const PORT = opt('port', 'COM4');

const port = new SerialPort({ path: PORT, baudRate: 115200, autoOpen: false });
let buf = '';
port.on('data', (d) => { buf += d.toString('utf8'); });
port.on('error', (e) => { console.error('串口:', e.message); process.exit(2); });

port.open(async () => {
  for (let i = 0; i < TIMES; i++) {
    buf = '';
    port.write('R:MEM\r\n');
    await new Promise((r) => setTimeout(r, 4000));
    const line = (buf.split('\n')[0] || '').trim();
    const m = /max:(\d+)/.exec(line);
    const u = /lua:(\d+)\/(\d+)/.exec(line);
    const ts = new Date().toISOString().slice(11, 19);
    console.log(ts, 'max=' + (m ? m[1] : '?').padStart(6),
      'used=' + (u ? String(u[1]).padStart(6) : '?'),
      'free=' + (u ? String(u[2] - u[1]).padStart(6) : '?'),
      line ? '' : '(无应答)');
    if (i < TIMES - 1) await new Promise((r) => setTimeout(r, GAP * 1000));
  }
  port.close();
  process.exit(0);
});
