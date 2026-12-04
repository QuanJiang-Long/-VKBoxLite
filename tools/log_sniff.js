// tools/log_sniff.js —— 抓设备日志(USB CDC 上的 debug 口)
// 用法: node tools\log_sniff.js [--port COM3] [--secs 30]
// 不给 --port 就把三个口都开一遍, 看哪个有输出(设备 log 口)
const path = require('path');
const { SerialPort } = require(path.join(__dirname, '..', 'frontend', 'node_modules', 'serialport'));

const argv = process.argv.slice(2);
function arg(n, d) { const i = argv.indexOf('--' + n); return i >= 0 && i + 1 < argv.length ? argv[i + 1] : d; }
const SECS = Number(arg('secs', '30'));
const ONE = arg('port', '');

const t0 = Date.now();
const el = () => String(Math.round((Date.now() - t0) / 1000)).padStart(4, ' ');

function sniff(p) {
  return new Promise((resolve) => {
    const port = new SerialPort({ path: p.path, baudRate: 115200, autoOpen: false });
    let buf = '', got = 0;
    port.on('data', (d) => {
      buf += d.toString('utf8');
      got += d.length;
      let i;
      while ((i = buf.indexOf('\n')) >= 0) {
        const line = buf.slice(0, i).replace(/\r$/, '');
        buf = buf.slice(i + 1);
        if (line) console.log(el() + 's [' + p.path + '] ' + line);
      }
    });
    port.on('error', (e) => {
      console.log(el() + 's [' + p.path + '] 打开失败: ' + e.message);
      resolve({ path: p.path, got: 0 });
    });
    port.open((err) => {
      if (err) {
        console.log(el() + 's [' + p.path + '] 打开失败: ' + err.message);
        return resolve({ path: p.path, got: 0 });
      }
      console.log(el() + 's [' + p.path + '] 已打开, 听日志…');
      setTimeout(() => {
        try { port.close(); } catch (e) {}
        resolve({ path: p.path, got });
      }, SECS * 1000);
    });
  });
}

(async () => {
  const ports = await SerialPort.list();
  const list = ONE ? ports.filter(p => p.path === ONE) : ports;
  if (!list.length) { console.log('没有匹配的串口'); process.exit(2); }
  await Promise.all(list.map(sniff));
  console.log('');
  console.log('(每个口听 ' + SECS + ' 秒; 有输出的那个就是 log 口)');
  process.exit(0);
})();
