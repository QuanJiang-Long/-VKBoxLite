// tools/cmd_usage.js —— 统计 svc/cmd.lua 内部各 helper 的引用行号
const fs = require('fs');
const lines = fs.readFileSync('firmware/svc/cmd.lua', 'utf8').split('\n');
const names = process.argv.slice(2);
for (const n of names) {
  const re = new RegExp('\\b' + n + '\\b');
  const hits = [];
  lines.forEach((l, i) => { if (re.test(l)) hits.push(i + 1); });
  console.log(String(hits.length).padStart(3), n.padEnd(24), hits.join(','));
}
