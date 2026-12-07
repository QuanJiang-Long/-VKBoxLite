#!/usr/bin/env node
// tools/capture_cmd.js —— 抓设备 command 面上的原始下行帧（不回执、不改状态）
//
// 用途：设备收到帧却"ignore"时，用它看平台到底发的是什么 operation。
// 注意：MQTT 用设备的 clientId，连上去会把设备顶掉（设备会自己重连并反向顶掉本工具）。
//       所以：订阅成功后【立刻】自己触发一次对账，抢在设备回来之前收帧。
//
//   node tools/capture_cmd.js --seconds 30 --token <Admin-Token> --reconcile 5
//   node tools/capture_cmd.js --seconds 30            (只监听，不触发)

const fs = require("fs");
const path = require("path");
const { MqttWs } = require("./lib/mqttws");

const argv = process.argv.slice(2);
function arg(n, d) { const i = argv.indexOf(n); return i >= 0 && argv[i + 1] ? argv[i + 1] : d; }
const FILE = arg("--file", path.join(__dirname, "..", ".local", "pair_VL20261012001.json"));
const SECONDS = Number(arg("--seconds", "30"));
const TOKEN = arg("--token", "");
const RECONCILE = arg("--reconcile", "");
const HOST = arg("--host", "https://dz.voltkun.com");

const cred = JSON.parse(fs.readFileSync(FILE, "utf8"));
const base = "$vkbox/v1/b/" + cred.bindingId + "/c/" + cred.credentialVersion;
const ts = () => new Date().toISOString().slice(11, 23);

async function reconcile(gw) {
  const r = await fetch(HOST + "/prod-api/devcom/config-sync/gateways/" + gw + "/reconcile", {
    method: "POST",
    headers: { "Content-Type": "application/json", Authorization: "Bearer " + TOKEN },
  });
  const t = await r.text();
  console.log(ts(), "RECONCILE", r.status, t.slice(0, 400));
}

(async () => {
  const c = new MqttWs();
  c.onClose = (code, reason) => console.log(ts(), "连接关闭", code, reason || "");
  c.onPub = (topic, payload) => {
    console.log(ts(), "<<", topic, payload.length + "B");
    console.log(payload.slice(0, 2000));
    console.log(ts(), "---");
  };
  await c.connect({ url: cred.url, clientId: cred.clientId, username: cred.username, password: cred.secret, clean: false, keepalive: 600 });
  console.log(ts(), "CONNACK ok clientId=" + cred.clientId);
  for (const t of [base + "/command", "$vkbox/v1/b/" + cred.bindingId + "/#"]) {
    try { const rc = await c.subscribe(t, 1); console.log(ts(), "SUB " + t + " rc=" + rc); }
    catch (e) { console.log(ts(), "SUB " + t + " 失败: " + e.message); }
  }
  if (TOKEN && RECONCILE) {
    try { await reconcile(RECONCILE); } catch (e) { console.log(ts(), "RECONCILE 失败", String(e)); }
  }
  console.log(ts(), "等 " + SECONDS + "s…");
  setTimeout(() => { try { c.close(); } catch (e) {} setTimeout(() => process.exit(0), 200); }, SECONDS * 1000);
})();
