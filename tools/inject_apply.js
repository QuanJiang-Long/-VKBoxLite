#!/usr/bin/env node
// tools/inject_apply.js —— PC 当"假平台": 把一份 config.apply 投给设备
//
// 平台那头还没给这台新设备配点表/触发下发, 但设备侧
//   "收到 config.apply -> 落盘 60 点 -> 回 result" 这条链必须先验。
//
// ⚠️ 为什么不能用别的 clientId(2026-12-04 实测):
//   新凭证的 ACL 认死了 clientId —— 用 "vkbox-<bindingId>-c3-pc" 连过去
//   直接 CONNACK rc=5(未授权)。
//
// 所以走【设备的 clientId + 持久会话】这条路:
//   1) PC 用设备的 clientId/账号连上去(cleanSession=false) -> broker 把设备
//      那条连接顶掉(设备侧会看到断开, 它的链路按 backoff 自动重连);
//   2) PC【不订阅】.../command, 直接把 config.apply 发到那个 topic
//      -> 没有订阅者, 消息【排队】在这个持久会话里;
//   3) PC 断开; 设备重连(同 clientId, cleanSession=false) -> 续上同一个会话
//      -> 收到排队的那帧 -> 落盘 60 点 -> 回 result。
//   设备侧的落盘结果看 R:STAT: platform_rev / platform_applied。
//
// 用法:
//   node tools\inject_apply.js --sn VL20261012001
//   node tools\inject_apply.js --sn VL20261012001 --file docs\samples\config-apply-node60.json
//   node tools\inject_apply.js --sn VL20261012001 --listen   (同时订 result, 只能看别人的设备)
const fs = require("fs");
const path = require("path");
const { MqttWs } = require("./lib/mqttws");

const argv = process.argv.slice(2);
function arg(n, d) { const i = argv.indexOf("--" + n); return i >= 0 && i + 1 < argv.length ? argv[i + 1] : d; }
function flag(n) { return argv.includes("--" + n); }
const SN = arg("sn", "VL20261012001");
const FILE = arg("file", path.join(__dirname, "..", "docs", "samples", "config-apply-node60.json"));
const WAIT = Number(arg("wait", "20"));

const credFile = path.join(__dirname, "..", ".local", "pair_" + SN + ".json");
if (!fs.existsSync(credFile)) { console.log("FAIL: 找不到 " + credFile); process.exit(2); }
const cred = JSON.parse(fs.readFileSync(credFile, "utf8"));
if (!fs.existsSync(FILE)) { console.log("FAIL: 找不到 " + FILE); process.exit(2); }
let body = fs.readFileSync(FILE, "utf8").replace(/^\uFEFF/, "");

const base = "$vkbox/v1/b/" + cred.bindingId + "/c/" + cred.credentialVersion;
const ts = () => new Date().toISOString().slice(11, 23);

// 把样例里的 bindingId / credentialVersion 换成这一台设备的, requestId 换成新的
try {
  const j = JSON.parse(body);
  j.bindingId = cred.bindingId;
  j.credentialVersion = cred.credentialVersion;
  j.requestId = "rq-inject-" + Date.now().toString(36);
  body = JSON.stringify(j);
} catch (e) {
  console.log("样例不是 JSON, 原样发: " + e.message);
}

(async () => {
  const c = new MqttWs();
  c.onClose = (code, reason) => console.log(ts(), "连接关闭", code, reason || "");
  c.onPub = async (topic, payload) => {
    console.log(ts(), "<<", topic, payload.length + "B");
    console.log(payload);
  };

  await c.connect({
    url: cred.url,
    clientId: cred.clientId,          // 必须是设备的 clientId(ACL 认死)
    username: cred.username,
    password: cred.secret,
    clean: false, keepalive: 1200,
  });
  console.log(ts(), "CONNACK ok  clientId=" + cred.clientId + "(顶掉设备那条连接)");

  if (flag("listen")) {
    const rc = await c.subscribe(base + "/result", 1);
    console.log(ts(), "SUBSCRIBE " + base + "/result → rc=" + rc);
  }

  console.log(ts(), ">> 发 config.apply (" + Buffer.byteLength(body) + "B) 到 " + base + "/command");
  await c.publish(base + "/command", body, 1);
  console.log(ts(), "没有订阅者 -> 这帧排队在持久会话里, 等设备重连取走");
  await new Promise(r => setTimeout(r, 3000));
  c.close();
  console.log(ts(), "已断开。设备应该在几秒内重连并落盘, 看 R:STAT 的 platform_rev/platform_applied");
  setTimeout(() => process.exit(0), 300);
})().catch((e) => { console.log("FAIL:", e.message); process.exit(1); });
