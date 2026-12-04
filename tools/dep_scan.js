// tools/dep_scan.js —— 扫一遍 require 关系 + 某个名字的用量
const fs = require('fs');
const path = require('path');
const root = path.join(__dirname, '..', 'firmware');

function walk(dir, out) {
  for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
    const p = path.join(dir, e.name);
    if (e.isDirectory()) walk(p, out);
    else if (e.name.endsWith('.lua')) out.push(p);
  }
  return out;
}

const files = walk(root, []);
const re = /require\s*\(?\s*["']([^"']+)["']/g;
const byMod = {};
for (const f of files) {
  const s = fs.readFileSync(f, 'utf8');
  const deps = new Set();
  let m;
  re.lastIndex = 0;
  while ((m = re.exec(s))) deps.add(m[1]);
  byMod[f] = deps;
}
const name = process.argv[2] || 'mbus';
console.log('=== 谁 require 了 ' + name + ' ===');
for (const f of files) {
  const deps = [...byMod[f]];
  if (deps.includes(name)) {
    const s = fs.readFileSync(f, 'utf8');
    const uses = (s.match(new RegExp('\\b' + name + '\\.', 'g')) || []).length;
    console.log('  ' + path.relative(root, f).padEnd(26) + ' 用量 ' + uses);
  }
}
console.log('=== 全部模块的 require 数 ===');
for (const f of files) {
  console.log('  ' + path.relative(root, f).padEnd(26) + ' ' + [...byMod[f]].join(', '));
}
