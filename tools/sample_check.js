// tools/sample_check.js —— 核对平台真实报文样本(设备侧解析器能不能吃下)
const fs = require('fs');
const path = require('path');

const p = path.join(__dirname, '..', 'docs', 'samples', 'config-apply-node60.json');
if (!fs.existsSync(p)) { console.log('样本不存在: ' + p); process.exit(0); }
const s = fs.readFileSync(p, 'utf8');
console.log('样本字节数:', s.length);
console.log('含 targeted=true:', /"targeted"\s*:\s*true/.test(s));
console.log('含 scope[]:', /"scope"\s*:\s*\[/.test(s));
console.log('含 devices[]:', /"devices"\s*:\s*\[/.test(s));
console.log('含 commInterfaces[]:', /"commInterfaces"\s*:\s*\[/.test(s));
console.log('properties 条数:', (s.match(/"id"\s*:\s*"A\d+"/g) || []).length);
const scope = /"scope"\s*:\s*\[\s*"([^"]+)"/.exec(s);
console.log('scope:', scope ? scope[1] : '(无)');
const dev = /"devices"\s*:\s*\[\s*\{[^}]*"name"\s*:\s*"([^"]+)"/.exec(s);
console.log('devices[0].name:', dev ? dev[1] : '(无)');
console.log('--- 头部 320 字节 ---');
console.log(s.slice(0, 320));
