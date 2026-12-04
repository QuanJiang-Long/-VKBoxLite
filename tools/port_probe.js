// tools/port_probe.js —— 扫一遍串口, 找出设备控制台(VUART)并读一条指令
// 用法: node tools\port_probe.js [命令...]
//   默认发 "R:INFO" 和 "R:SN", 各等 2s
const path = require('path');
const { SerialPort } = require(path.join(__dirname, '..', 'frontend', 'node_modules', 'serialport'));

const CMDS = process.argv.slice(2);
const cmds = CMDS.length ? CMDS : ['R:INFO', 'R:SN'];
const BAUD = 115200;

function probe(p) {
  return new Promise((resolve) => {
    const port = new SerialPort({ path: p.path, baudRate: BAUD, autoOpen: false });
    let buf = '';
    let done = false;
    const finish = (ok, out) => {
      if (done) return;
      done = true;
      try { port.close(); } catch (e) {}
      resolve({ path: p.path, ok, out });
    };
    port.on('data', (d) => { buf += d.toString('utf8'); });
    port.on('error', (e) => finish(false, String(e.message)));
    port.open(async (err) => {
      if (err) return finish(false, err.message);
      for (const c of cmds) {
        port.write(c + '\r\n');
        await new Promise(r => setTimeout(r, 1800));
      }
      await new Promise(r => setTimeout(r, 800));
      finish(buf.trim().length > 0, buf.trim());
    });
  });
}

(async () => {
  const ports = await SerialPort.list();
  for (const p of ports) {
    const r = await probe(p);
    console.log('==== ' + p.path + (p.friendlyName ? '  (' + p.friendlyName + ')' : '') + ' ====');
    console.log(r.out ? r.out : '(无输出)');
    console.log('');
  }
  process.exit(0);
})();
