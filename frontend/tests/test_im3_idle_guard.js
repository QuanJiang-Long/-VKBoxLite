// test_im3_idle_guard.js
//
// 12-01: 原 im-3 规定「idle 档导入/导出都禁用」，现改为【允许】。
//   原因：配置存的是 poll 槽，与当前档位无关；而 idle 档没加载轮询/采集链，
//   正是 60 点提交余量最宽的地方（实测 idle 提交 +5.6KB / manual 提交 +17.6KB）。
//   大表建议流程：空闲 idle 导入+保存 → 再切 manual 起轮询。
// 仍然保留的守卫：
//   1. setPortState / syncTabs：btnImport 在 platform 和 sniff 档仍然禁用
//   2. btnExport 只跟串口走（platform / sniff / idle 都允许导出）
//   3. idle 档 title 给出"大表建议在 idle 下保存后再切 manual"的提示

const fs = require('fs');
const path = require('path');
const { assertEq } = require('./setup');

const appJs = fs.readFileSync(path.join(__dirname, '..', 'renderer', 'app.js'), 'utf8');

// 1. setPortState 的 btnImport 守卫
const importBlockMatch = appJs.match(/if\s*\(el\.btnImport\)\s*\{[\s\S]*?\n  \}/);
assertEq(!!importBlockMatch, true, 'setPortState 里 btnImport 守卫块存在');
assertEq(/isPlatform\(S\.mode\)/.test(importBlockMatch[0]), true,
  'platform 档仍禁导入');
assertEq(/S\.mode\s*===\s*'sniff'/.test(importBlockMatch[0]), true,
  'sniff 档仍禁导入');
assertEq(!/blocked\s*=\s*[^\n]*S\.mode\s*===\s*'idle'/.test(importBlockMatch[0]), true,
  'idle 不在 btnImport 禁用条件里 (12-01 放开)');
assertEq(/S\.mode\s*===\s*'idle'\s*\?\s*'导入配置文件/.test(importBlockMatch[0]), true,
  'idle 档 title 是"允许导入"的提示');

// 2. setPortState 的 btnExport 守卫：只跟串口走
const exportBlockMatch = appJs.match(/if\s*\(el\.btnExport\)\s*\{[\s\S]*?\n  \}/);
assertEq(!!exportBlockMatch, true, 'setPortState 里 btnExport 守卫块存在');
assertEq(/blocked\s*=\s*!open\s*;/.test(exportBlockMatch[0]), true,
  'btnExport blocked 只看串口（idle/platform/sniff 都能导出）');
assertEq(!/isPlatform\(S\.mode\)/.test(exportBlockMatch[0]), true,
  'btnExport 不含 isPlatform');
assertEq(!/S\.mode\s*===\s*'idle'/.test(exportBlockMatch[0]), true,
  'btnExport 不含 idle（12-01 放开）');

// 3. syncTabs 守卫与 setPortState 一致
const syncTabsBody = appJs.substring(
  appJs.indexOf('function syncTabs'),
  appJs.indexOf('function syncTabs') + 2400);
assertEq(/isPlatform\(mode\)/.test(syncTabsBody), true,
  'syncTabs 里 platform 仍禁导入');
assertEq(/mode\s*===\s*'sniff'/.test(syncTabsBody), true,
  'syncTabs 里 sniff 仍禁导入');

const syncImportStart = syncTabsBody.indexOf('if (el.btnImport)');
assertEq(syncImportStart > 0, true, 'syncTabs 段内有 btnImport 守卫块');
const syncImportBlock = syncTabsBody.substring(syncImportStart, syncImportStart + 700);
assertEq(!/blocked\s*=\s*[^\n]*mode\s*===\s*'idle'/.test(syncImportBlock), true,
  'syncTabs 里 idle 不在 btnImport 禁用条件里 (12-01 放开)');

const syncExportStart = syncTabsBody.indexOf('if (el.btnExport)');
assertEq(syncExportStart > 0, true, 'syncTabs 段内有 btnExport 守卫块');
const syncExportBlock = syncTabsBody.substring(syncExportStart, syncExportStart + 500);
assertEq(!/isPlatform\(mode\)/.test(syncExportBlock), true,
  'syncTabs btnExport 守卫不含 isPlatform');

console.log('PASS: 12-01 idle 档允许导入/导出（配置在 poll 槽，idle 保存余量最宽）；'
  + 'platform/sniff 仍禁导入');
