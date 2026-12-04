// tools/snap_check.js —— 检查烧录快照: BUILD_ID / 新模块是否在 / 是否被引用
const fs = require('fs');
const path = require('path');

const snaps = ['build/lua_burn', 'build/lua_burn_prod'];
for (const s of snaps) {
  const main = fs.readFileSync(path.join(s, 'main.lua'), 'utf8');
  const bid = (main.match(/BUILD_ID\s*=\s*"([^"]+)"/) || [])[1];
  const files = [];
  (function walk(d) {
    for (const e of fs.readdirSync(d, { withFileTypes: true })) {
      const p = path.join(d, e.name);
      if (e.isDirectory()) walk(p);
      else if (e.name.endsWith('.lua')) files.push(path.relative(s, p).replace(/\\/g, '/'));
    }
  })(s);
  const hasApply = files.includes('svc/apply.lua');
  console.log(
    s.padEnd(22),
    'BUILD_ID=' + bid,
    '| lua 文件', files.length,
    '| svc/apply.lua', hasApply ? '在' : '缺!',
    '| main 引用 svc/apply:', main.includes('svc/apply') ? '是' : '否'
  );
}
