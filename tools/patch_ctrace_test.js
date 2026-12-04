// tools/patch_ctrace_test.js —— 一次性: 测试里的 load_cmd 也要清 svc/apply
const fs = require('fs');
const p = 'tests/lua/test_cmd_ctrace.lua';
let s = fs.readFileSync(p, 'utf8');
const old = '    package.loaded["svc/cmd"] = nil\n    package.loaded["util"] = nil';
if (s.indexOf(old) < 0) {
  console.error('not found');
  process.exit(1);
}
s = s.replace(old, [
  '    package.loaded["svc/cmd"] = nil',
  '    -- 2026-12-04: 提交路径(含 trc 采样)搬到 svc/apply, 它也在加载期取 rtos,',
  '    -- 必须一起重载 —— 不然"没有 rtos"那条用例读到的是上个实例的 rtos。',
  '    package.loaded["svc/apply"] = nil',
  '    package.loaded["util"] = nil'
].join('\n'));
fs.writeFileSync(p, s);
console.log('patched');
