// tools/legacy_scan.js —— 扫 U1..U7 / D1..D4 老协议残留(按名字, 区分代码与注释)
const fs = require('fs');
const path = require('path');
function walk(d, out) {
  for (const e of fs.readdirSync(d, { withFileTypes: true })) {
    const p = path.join(d, e.name);
    if (e.isDirectory()) walk(p, out);
    else if (e.name.endsWith('.lua')) out.push(p);
  }
  return out;
}
const files = walk('firmware', []);
const names = process.argv.slice(2);
const isComment = (l) => /^\s*--/.test(l);
for (const n of names) {
  const code = [], com = [];
  for (const f of files) {
    const L = fs.readFileSync(f, 'utf8').split(/\r?\n/);
    L.forEach((l, i) => {
      if (!l.includes(n)) return;
      // 跳过定义行本身里的 "M.NAME" 之外? 不跳, 定义也是要摘的
      if (isComment(l)) com.push(path.relative('firmware', f) + ':' + (i + 1));
      else code.push(path.relative('firmware', f) + ':' + (i + 1));
    });
  }
  console.log(n.padEnd(26), '代码', code.length ? code.join(' ') : '-', '| 注释', com.length);
}
