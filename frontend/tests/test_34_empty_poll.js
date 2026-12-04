// test_34_empty_poll.js
//
// 34-fix: 空配置不起轮询 (manual + platform 都要)
//
// 改动:
//   - lua/cfg.lua: 新增 has_poll_cfg() / has_pull_cfg()
//   - lua/bus/ctrl.lua: 模式 + 槽为空时, 跳过 poll.start
//   - lua/svc/cmd.lua: W:CFG 末尾补 poll.start (34-fix 副作用的兜底)
//   - lua/iot/iot.lua: 区分 fail 和 apply_fail
//   - frontend/renderer/app.js: waitPullDone 识别 apply_fail

const fs = require('fs');
const path = require('path');
const { assertEq } = require('./setup');

// 换行归一化: Windows 下 git autocrlf 检出 CRLF, 断言里的 '\n' 字面会全落空
const norm = s => s.replace(/\r\n/g, '\n');
const cfgLua = norm(fs.readFileSync(path.join(__dirname, '..', '..', 'firmware', 'cfg.lua'), 'utf8'));
const ctrlLua = norm(fs.readFileSync(path.join(__dirname, '..', '..', 'firmware', 'bus', 'ctrl.lua'), 'utf8'));
const cmdLua = norm(fs.readFileSync(path.join(__dirname, '..', '..', 'firmware', 'svc', 'cmd.lua'), 'utf8'));
const iotLua = norm(fs.readFileSync(path.join(__dirname, '..', '..', 'firmware', 'iot', 'iot.lua'), 'utf8'));
const appJs = norm(fs.readFileSync(path.join(__dirname, '..', 'renderer', 'app.js'), 'utf8'));

// === 1. cfg.lua: has_poll_cfg / has_pull_cfg 函数存在 ===
assertEq(/function M\.has_poll_cfg\(\)/.test(cfgLua), true,
  'cfg.lua: has_poll_cfg() 函数存在');
assertEq(/function M\.has_pull_cfg\(\)/.test(cfgLua), true,
  'cfg.lua: has_pull_cfg() 函数存在');

// 它们的实现要看 src=="fskv" 和 #regs>0
// 用 substring 取出整个函数体 (因为 has_poll_cfg 里有 if...end, 单纯 regex 取到
// 第一个 end 就停了)
const hasPollStart = cfgLua.indexOf('function M.has_poll_cfg()');
const hasPollEnd = cfgLua.indexOf('function M.has_pull_cfg()');
assertEq(hasPollStart > 0, true, '能找到 has_poll_cfg 函数');
if (hasPollStart > 0 && hasPollEnd > 0) {
  const body = cfgLua.substring(hasPollStart, hasPollEnd)
    .split('\n').filter(l => !/^\s*--/.test(l)).join('\n');
  // Lua 用 ~= 不是 !=
  // (实现后来重构成 src_of(K_POLL): src 变量做比较, 语义不变 —— src=="fskv" 才算有)
  assertEq(/src\s*[~=!]=\s*["']fskv["']/.test(body), true,
    'has_poll_cfg: 看 poll_src() 和 "fskv" 比较');
  assertEq(/#\(c\.regs\s*or\s*\{\}\)\s*>\s*0/.test(body), true,
    'has_poll_cfg: #regs>0 才算有');
}

// === 2. ctrl.lua: 空配置不起轮询 (manual + platform) ===
// 找 ctrl.switch_mode 中的 poll.start 段, 看条件
const pollStartBlock = ctrlLua.match(/local\s+slot\s*=\s*SLOT\[mode\][\s\S]+?if have_cfg[\s\S]+?else[\s\S]+?log\.info[\s\S]+?end/);
assertEq(!!pollStartBlock, true, '能找到 ctrl.lua poll.start 决策块');
if (pollStartBlock) {
  // 条件: mode == "manual" 时用 has_poll_cfg, mode == "platform" 时用 has_pull_cfg
  assertEq(/mode\s*==\s*["']manual["'][\s\S]+?has_poll_cfg/.test(pollStartBlock[0]), true,
    'manual 档: 用 has_poll_cfg()');
  assertEq(/mode\s*==\s*["']platform["'][\s\S]+?has_pull_cfg/.test(pollStartBlock[0]), true,
    'platform 档: 用 has_pull_cfg()');
  // 34-fix 注释存在
  assertEq(/34-fix:.*空.*不起|34-fix:.*空配置/.test(ctrlLua), true,
    'ctrl.lua 有 34-fix 注释 (空配置不起轮询)');
}

// === 3. svc/apply.lua: 配置提交路径补 poll.start (34-fix 兜底) ===
// (2026-11-11 起 W:CFG/W:CFINISH 的提交逻辑收敛进 commit_config(), 两条
//  上传路径共用 —— poll.start 兜底也跟着搬进去了)
// ⚠️ 2026-12-04: commit_config 的实现搬到 svc/apply.lua 了(见那里的文件头:
//   平台下发那一刻内存最紧, 不能为了落盘把 69KB 的命令层拉进来)。cmd.lua 里
//   现在只有一行 local commit_config = apply.commit —— 断言要看实现, 得看
//   apply.lua; 调用点仍留在 cmd.lua。
const applyLua = norm(fs.readFileSync(path.join(__dirname, '..', '..', 'firmware', 'svc', 'apply.lua'), 'utf8'));
const commitFn = applyLua.match(/function M\.commit\(t\)[\s\S]+?\nend/);
assertEq(!!commitFn, true, '能找到 commit_config 函数 (svc/apply.lua)');
assertEq(/local commit_config = apply\.commit/.test(cmdLua), true,
  'cmd.lua: 调用点指向 apply.commit (提交实现在 svc/apply.lua)');
if (commitFn) {
  const body = commitFn[0].split('\n').filter(l => !/^\s*--/.test(l)).join('\n');
  // 补起 poll: in_poll_mode && !is_running → poll.start(slot)
  assertEq(/in_poll_mode/.test(body), true,
    'W:CFG: 用 in_poll_mode 决定是否起 poll');
  assertEq(/not\s+poll\.is_running\(\)/.test(body), true,
    'W:CFG: poll 没起时补起 (34-fix 副作用)');
  // 注释: 34-fix
  // 在 commit_config 全文找 34-fix 注释 + poll.start 调用 (语义断言)。
  // 不再用 "34-fix[|..200]补起[|..100]poll" 的字符窗口 —— 限近距离搜词
  // 会被注释重排/深缩进/换行符挤爆 (实测超窗 9 字符, 与代码对错无关)
  assertEq(/34-fix/.test(commitFn[0]) && /poll\.start/.test(commitFn[0]), true,
    'commit_config: 34-fix 注释 + poll.start 补起都在 (W:CFG/W:CFINISH 共用)');
}

// === 4. iot.lua: apply_fail 状态 ===
// ⚠️ 2026-12: 原来这里断言 pull_finish("apply_fail", ...) —— 那套老平台的
//   拉取状态机(connecting/helloing/waiting/apply_fail)整个退役了, iot.lua 里
//   已经没有 pull_finish。平台档的落盘失败现在体现在 vkboxlite_link 的
//   S.failed / last_err 上, R:STAT 的 platform.failed 能看到。
assertEq(/pull_finish/.test(iotLua), false,
  'iot.lua: 老拉取状态机(pull_finish)已退役');
assertEq(/failed\s*=\s*S\.failed/.test(iotLua), true,
  'iot.lua: 失败计数还在 (R:STAT 看得到)');
assertEq(/platform_rev|platform_applied/.test(iotLua), true,
  'iot.lua: R:STAT 带平台的 revision/appliedVersion (新协议的落盘结果)');

// === 5. app.js: waitPullDone 识别 apply_fail ===
// 不用 regex 取整个函数 (函数里有多处 return false, regex 贪婪/非贪婪会卡
// 在第一个 return). 直接在 app.js 中找关键模式
assertEq(/if\s*\(\s*pull\.state\s*===\s*['"]apply_fail['"]\s*\)/.test(appJs), true,
  'app.js: 识别 pull.state === "apply_fail"');
assertEq(/拉取到配置但应用失败|平台配置不适用/.test(appJs), true,
  'app.js: apply_fail 时给用户精确提示');

console.log('PASS: 34-fix 空配置不起轮询 (manual + platform), W:CFG 兜底补起, apply_fail 状态 (5 个分类通过)');
