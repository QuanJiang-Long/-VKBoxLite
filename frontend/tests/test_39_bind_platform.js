// test_39_bind_platform.js
//
// 2026-12: 平台绑定($vkbox/v1)。
//   平台档的 MQTT 凭据不再走 W:MQTT —— 那份是【手动档用户自己的 broker】。
//   平台这一份是配对工具签发的(bindingId/clientId/用户名/密钥/节点号),
//   设备只认这份(存 fskv 的 vb_bind), 两套凭证互不覆盖。
//
// 本测试锁住三件事:
//   1. 设备端注册了 W:BIND / R:BIND, 且 W:BIND 写的是 vkboxlite_link;
//   2. 前端 protocol.js 有 writeBind / readBind;
//   3. platform 档 MQTT 子页有绑定面板, 按钮接上 writeBind/readBind;
//   4. ⚠️ 手动档的 W:MQTT 通路没被改坏(两套凭证是分开的)

const fs = require('fs');
const path = require('path');
const { assertEq } = require('./setup');

const root = path.join(__dirname, '..', '..');
const cmdLua = fs.readFileSync(path.join(root, 'firmware', 'svc', 'cmd.lua'), 'utf8');
const iotLua = fs.readFileSync(path.join(root, 'firmware', 'iot', 'iot.lua'), 'utf8');
const protocol = fs.readFileSync(path.join(root, 'frontend', 'protocol.js'), 'utf8');
const indexHtml = fs.readFileSync(path.join(root, 'frontend', 'renderer', 'index.html'), 'utf8');
const appJs = fs.readFileSync(path.join(root, 'frontend', 'renderer', 'app.js'), 'utf8');
const cfgJs = fs.readFileSync(path.join(root, 'frontend', 'renderer', 'cfg.js'), 'utf8');

// ---------- 1. 设备端 ----------
assertEq(/M\.reg\(\s*["']W:BIND["']/.test(cmdLua), true,
  '设备端: W:BIND handler 已注册 (cmd.lua)');
assertEq(/M\.reg\(\s*["']R:BIND["']/.test(cmdLua), true,
  '设备端: R:BIND handler 已注册 (cmd.lua)');
assertEq(/require\s*,?\s*["']iot\/vkboxlite_link["']/.test(cmdLua), true,
  '设备端: W:BIND 落到 vkboxlite_link (不是 iot/mqttcfg)');

// W:BIND 里必须调 set_binding, 而不是 mqttcfg.save —— 后者会被 normalize
// 清掉手动档的 user/pass
const wBind = cmdLua.indexOf('M.reg("W:BIND"');
if (wBind > 0) {
  const body = cmdLua.substring(wBind, wBind + 1200);
  assertEq(/set_binding/.test(body), true,
    '设备端: W:BIND 调 link.set_binding()');
  assertEq(/mqttcfg\.save|mqtt_cfg\.save/.test(body), false,
    '设备端: W:BIND 不碰 mqttcfg (手动档凭证不被清)');
}

// ---------- 2. 协议 ----------
assertEq(/writeBind:\s*\(o\)\s*=>\s*['"]W:BIND=/.test(protocol), true,
  '协议: Protocol.Enc.writeBind() 已注册 (protocol.js)');
assertEq(/readBind:\s*\(\s*\)\s*=>\s*['"]R:BIND['"]/.test(protocol), true,
  '协议: Protocol.Enc.readBind() 已注册 (protocol.js)');

// ---------- 3. 前端 UI ----------
assertEq(/id="pBtnBind"/.test(indexHtml), true,
  'UI: platform 档有「写入绑定」按钮 (index.html)');
assertEq(/id="pBindJson"/.test(indexHtml), true,
  'UI: platform 档有绑定凭据输入框 (index.html)');
assertEq(/id="pBtnBindStat"/.test(indexHtml), true,
  'UI: platform 档有「查绑定状态」按钮 (index.html)');
assertEq(/el\.pBtnBind\.onclick\s*=\s*writeBind/.test(appJs), true,
  '前端: pBtnBind 接到 writeBind (app.js)');
assertEq(/el\.pBtnBindStat\.onclick\s*=\s*readBind/.test(appJs), true,
  '前端: pBtnBindStat 接到 readBind (app.js)');
assertEq(/async function writeBind\(\)/.test(cfgJs), true,
  '前端: writeBind() 已实现 (cfg.js)');
assertEq(/async function readBind\(\)/.test(cfgJs), true,
  '前端: readBind() 已实现 (cfg.js)');
// pair_*.json 的字段名兼容: secret / credentialVersion / url
assertEq(/o\.password\s*\|\|\s*o\.secret/.test(cfgJs), true,
  '前端: 兼容 pair_*.json 的 secret 字段名 (cfg.js)');
assertEq(/o\.credVer\s*\|\|\s*o\.credentialVersion/.test(cfgJs), true,
  '前端: 兼容 pair_*.json 的 credentialVersion 字段名 (cfg.js)');

// ---------- 4. 两套凭证必须是分开的 ----------
// iot.set_manual 不再改 mqttcfg: 切 platform 不能清掉手动档的 user/pass
const setManual = iotLua.indexOf('function M.set_manual(');
if (setManual > 0) {
  const body = iotLua.substring(setManual, setManual + 1600);
  assertEq(/mqttcfg\.save/.test(body), false,
    '设备端: set_manual 不写 mqttcfg (切档不清手动档凭证)');
  assertEq(/mode\s*==\s*["']platform["']/.test(body), true,
    '设备端: set_manual 按 mode 分流 (platform / manual / sniff)');
}
// 手动档的 W:MQTT 通路还在
assertEq(/M\.reg\(\s*["']W:MQTT["']/.test(cmdLua), true,
  '设备端: W:MQTT 仍在 (手动档用户自己的 broker 通路保留)');

console.log('PASS: 39 平台绑定 W:BIND/R:BIND + 前端绑定面板 + 两套凭证分离');
