#!/usr/bin/env node
// tools/inject_apply.js —— PC 当"假平台": 把一份 config.apply 打到设备的 command topic
//
// 用途: 平台那头还没给这台新设备配点表/没触发下发, 但设备侧
//   "收到 config.apply -> 落盘 60 点 -> 回 result" 这条链必须先验。
//   本工具用【另一个 clientId】连同一个 binding(不能用设备的 clientId,
//   同 clientId 会把设备踢下线), 订 .../result 收设备的回执。
//
// 用法:
//   node tools\inject_apply.js --sn VL20261012001
//   node tools\inject_apply.js --sn VL20261012001 --file docs\samples\config-apply-node60.json
const fs = require("fs");
const path = require("path");
const { MqttWs } = require("./lib/mqttws");

const argv = process.argv.slice(2);
function arg(n, d) { const i = argv.indexOf("--" + n); return i >= 0 && i + 1 < argv.length ? argv[i + 1] : d; }
const SN = arg("sn", "VL20261012001");
const FILE = arg("file", path.join(__dirname, "..", "docs", "samples", "config-apply-node60.json"));
const WAIT = Number(arg("wait", "90"));

const credFile = path.join(__dirname, "..", ".local", "pair_" + SN + ".json");
if (!fs.existsSync(credFile)) { console.log("FAIL: 找不到 " + credFile); process.exit(2); }
const cred = JSON.parse(fs.readFileSync(credFile, "utf8"));
if (!fs.existsSync(FILE)) { console.log("FAIL: 找不到 " + FILE); process.exit(2); }
let body = fs.readFileSync(FILE, "utf8");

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
  let got = false;
  c.onClose = (code, reason) => console.log(ts(), "连接关闭", code, reason || "");
  c.onPub = async (topic, payload) => {
    console.log(ts(), "<<", topic, payload.length + "B");
    console.log(payload);
    if (topic.endsWith("/result")) { got = true; }
  };

  await c.connect({
    url: cred.url,
    clientId: cred.clientId + "-pc",     // 不能用设备的 clientId(会把设备踢下线)
    username: cred.username,
    password: cred.secret,
    clean: false, keepalive: 1200,
  });
  console.log(ts(), "CONNACK ok  clientId=" + cred.clientId + "-pc");
  const rc = await c.subscribe(base + "/result", 1);
  console.log(ts(), "SUBSCRIBE " + base + "/result → rc=" + rc + (rc === 0x80 ? " (被拒!)" : ""));

  console.log(ts(), ">> 发 config.apply (" + Buffer.byteLength(body) + "B) 到 " + base + "/command");
  await c.publish(base + "/command", body, 1);

  const t0 = Date.now();
  while (Date.now() - t0 < WAIT * 1000) {
    await new Promise(r => setTimeout(r, 500));
    if (got) break;
  }
  console.log(ts(), got ? "收到设备的 result ✔" : "超时: 没收到 result");
  c.close();
  setTimeout(() => process.exit(got ? 0 : 1), 300);
})().catch((e) => { console.log("FAIL:", e.message); process.exit(1); });
