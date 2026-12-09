// tools/con_cmd.js —— 往设备控制台(VUART)发指令并回显
// 用法: node tools\con_cmd.js [--port COM4] [--wait 1500] "R:INFO" "W:MODE=manual"
//   --wait  每条指令之后等多久(ms), 默认 1500
// 为什么单独一个: port_probe.js 是"扫全部串口找控制台", 每次 10s 起; 这里只开一个口。
const path = require('path');
const { SerialPort } = require(path.join(__dirname, '..', 'frontend', 'node_modules', 'serialport'));

const argv = process.argv.slice(2);
function opt(name, d) {
  const i = argv.indexOf('--' + name);
  if (i < 0) return d;
  const v = argv[i + 1];
  argv.splice(i, 2);
  return v;
}
const PORT = opt('port', process.env.VKBOX_PORT || 'COM4');
const WAIT = Number(opt('wait', process.env.VKBOX_WAIT || '1500'));
const cmds = argv.filter((a) => a && !a.startsWith('--'));
if (!cmds.length) {
  console.log('用法: node tools\\con_cmd.js [--port COM4] [--wait 1500] "R:INFO" ...');
  process.exit(2);
}

const port = new SerialPort({ path: PORT, baudRate: 115200, autoOpen: false });
let buf = '';
port.on('data', (d) => { buf += d.toString('utf8'); });

port.open(async (err) => {
  if (err) { console.log('打开 ' + PORT + ' 失败: ' + err.message); process.exit(2); }
  for (const c of cmds) {
    console.log('>> ' + c);
    port.write(c + '\r\n');
    await new Promise((r) => setTimeout(r, WAIT));
  }
  await new Promise((r) => setTimeout(r, 400));
  try { port.close(); } catch (e) {}
  console.log('---- 回显 ----');
  console.log(buf.trim());
  process.exit(0);
});
