// test_p_platform_v1_sync.js —— 2026-12-09: 前端跟随 $vkbox/v1 与"保存才跟随"
//
// 背景(设备端口径, 已定稿):
//   1) platform 档没有"拉取握手"了: 设备连上就发 config.report/node.register,
//      平台按需下发 config.apply, 设备收到自己落盘 + 软重启。
//   2) 切档(W:MODE)不写 boot_mode; 只有"配置真的保存了"那一刻, 设备把
//      boot_mode 对齐到当前运行档(svc/apply.lua reboot_now)。
//   3) W:BOOTMODE 会顺手清掉别的档的配置(同一时刻只留该档)。
//   4) 设备寄存器行上限 128(firmware/core/config.lua MAX_REGS)。
//
// 这个测试守的是前端这几处文案/逻辑别再退回旧协议。
const fs = require('fs');
const path = require('path');
const { assertEq, assertTrue } = require('./setup');

const read = (p) => fs.readFileSync(path.join(__dirname, '..', p), 'utf8');
const appJs = read('renderer/app.js');
const cfgJs = read('renderer/cfg.js');
const indexHtml = read('renderer/index.html');

const T = [];
function check(name, cond) {
  assertTrue(cond, name);
  T.push(name);
}

// ---------- 1. platform 拉的"done"= 已连上, 不是"已生效" ----------
check('waitPullDone 里 done 的文案是"等待平台下发"(不是"拉取并生效")',
  /pull\.state === 'done'[\s\S]{0,400}?等待平台下发/.test(appJs));
check('waitPullDone 不再写"平台配置已拉取并生效"',
  !/平台配置已拉取并生效/.test(appJs));
check('waitPullDone 成功后刷新平台绑定面板(readBind)', /pull\.state === 'done'[\s\S]{0,700}?readBind\(\)/.test(appJs));

// pullStateText: 只有 connecting/done 两态, done + 没轮询 = 等待下发
const pst = appJs.match(/function pullStateText[\s\S]+?\n\}/);
check('能找到 pullStateText', !!pst);
if (pst) {
  check('pullStateText: connecting -> 连接平台中',
    /state === 'connecting'[\s\S]{0,80}?连接平台中/.test(pst[0]));
  check('pullStateText: done + 没轮询 -> 已连平台，等待下发',
    /state === 'done'[\s\S]{0,120}?等待下发/.test(pst[0]));
  check('pullStateText 不再有旧状态机 helloing/waiting 的文案',
    !/helloing|waiting/.test(pst[0]));
}

// ---------- 2. 「重新上报」= 先查绑定, 再 W:PULLCFG, 不等下发 ----------
const pullFn = cfgJs.match(/async function pullCfg\(\)[\s\S]+?\n\}/);
check('能找到 pullCfg', !!pullFn);
if (pullFn) {
  const b = pullFn[0];
  check('pullCfg: 未绑定就不上报(先读 R:BIND 判 paired)', /readBind\(\)[\s\S]{0,300}?paired/.test(b));
  check('pullCfg: 只等链路连上(state === done), 不等"配置已下发"', /state === 'done'/.test(b));
  check('pullCfg: 不再回填表单(fillFormFromPlatform 已移除)', !/fillFormFromPlatform/.test(b));
  check('pullCfg: 不再依赖旧字段 autosaved/skipped/renamed',
    !/autosaved|\.skipped|\.renamed/.test(b));
}

// ---------- 3. 保存配置后必须回读并说明开机档已跟随 ----------
const saveFn = cfgJs.match(/async function saveCfg\(\)[\s\S]+?\n\}/);
check('能找到 saveCfg', !!saveFn);
if (saveFn) {
  const b = saveFn[0];
  check('saveCfg: 等设备回来后调用 readBootMode', /waitDeviceBack\(\)[\s\S]{0,1200}?readBootMode\(\)/.test(b));
  check('saveCfg: 明说"开机默认模式已跟随当前档"', /开机默认模式已跟随当前档/.test(b));
  check('saveCfg: 处理"用户改过开机档但没保存"被覆盖的情况', /bootWasDirty/.test(b));
}

// ---------- 4. W:BOOTMODE 会清别的槽, 前端必须先讲清 ----------
const bootFn = appJs.match(/async function saveBootMode[\s\S]+?\n\}/);
check('能找到 saveBootMode', !!bootFn);
if (bootFn) {
  const b = bootFn[0];
  check('saveBootMode: 设 manual/platform/sniff 前弹确认(会清槽)', /wipe[\s\S]{0,200}?askConfirm/.test(b));
  check('saveBootMode: 把设备回包里的 cleared 显示出来', /cleared/.test(b));
}

// ---------- 5. 128 行预检(设备端 MAX_REGS) ----------
check('saveCfg: 超过 128 行在上传前就拦下', /regs\.length > 128/.test(cfgJs));
check('128 的提示里写了"设备上限 128 行"', /超过设备上限 128 行/.test(cfgJs));

// ---------- 6. 平台绑定面板显示 $vkbox/v1 同步字段 ----------
for (const id of ['pBindNode', 'pBindCred', 'pBindLink', 'pBindRev', 'pBindVer', 'pBindRpc', 'pBindCnt']) {
  check('index.html 有 ' + id, new RegExp('id="' + id + '"').test(indexHtml));
  check('readBind 填 ' + id, new RegExp("bindRow\\('" + id + "'").test(cfgJs));
}
check('readBind 显示 desired_version 与 appliedVersion 的差距',
  /desired_version/.test(cfgJs) && /appliedVersion/.test(cfgJs));
check('readBind 显示最近一条 RPC 应答(last_rpc)', /last_rpc/.test(cfgJs));
check('topics 里连应答面 resp 一起显示', /t\.resp/.test(cfgJs));

// ---------- 7. 页面文案不再说"拉取配置"当协议动作 ----------
check('MODE_LABEL platform 改成「平台」', /platform: 'platform（平台）'/.test(appJs));
check('index.html 平台卡不再写"进入即向平台要配置"', !/进入即向平台要配置/.test(indexHtml));
check('index.html 说明"切换本身不会改开机默认模式"', /切换本身不会改开机默认模式/.test(indexHtml));
check('index.html 说明保存配置时开机档会跟随', /保存配置时设备会把开机档自动对齐/.test(indexHtml));

console.log('PASS: $vkbox/v1 前端同步语义 + 保存才跟随 boot_mode + 128 行预检 (' +
  T.length + ' 个测试点通过)');
