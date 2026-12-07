// tools/cfg_write_light.js —— 把一份配置写进设备的【手动槽 ds_poll】
//
// 用途(2026-12-04 真机验收):
//   平台下发 60 点之前, 设备得先"声明"自己有哪 60 个点, 平台接管(takeover)
//   才会 takenOver=60 并触发下发 —— 否则是死循环(设备报的点来自平台给的槽,
//   平台槽空 → 报 0 → 平台不接管 → 不下发)。
//   而 svc/cmd 的源码 42KB, 在 platform 档的池子里常常加载不进去,
//   所以这条走【轻量路径】: firmware/svc/probe.lua 的 W:CFG=<json>。
//
// 用法:
//   node tools\cfg_write_light.js --file .local\cfg_poll_backup.json
//   node tools\cfg_write_light.js --file .local\cfg_poll_backup.json --port COM4
const fs = require('fs');
const path = require('path');
const { SerialPort } = require(path.join(__dirname, '..', 'frontend', 'node_modules', 'serialport'));

const args = process.argv.slice(2);
function opt(n, d) { const i = args.indexOf('--' + n); return i >= 0 && args[i + 1] ? args[i + 1] : d; }
const FILE = opt('file', path.join(__dirname, '..', '.local', 'cfg_poll_backup.json'));
const PORT = opt('port', process.env.VKBOX_PORT || 'COM4');

const raw = fs.readFileSync(FILE, 'utf8');
const cfg = JSON.parse(raw);
const payload = 'W:CFG=' + JSON.stringify(cfg);
console.log('要写的配置: ' + (cfg.regs || []).length + ' 点, 报文 ' + payload.length + ' 字节');

const port = new SerialPort({ path: PORT, baudRate: 115200, autoOpen: false });
let buf = '';
port.on('data', (d) => { buf += d.toString('utf8'); });
port.on('error', (e) => { console.error('串口:', e.message); process.exit(2); });

port.open(() => {
  buf = '';
  port.write(payload + '\r\n');
  setTimeout(() => {
    const line = (buf.split('\n')[0] || '').trim();
    console.log('设备回: ' + (line || '(无应答)'));
    port.close();
    process.exit(line.indexOf('RET:CFG=OK') === 0 ? 0 : 1);
  }, 6000);
});
