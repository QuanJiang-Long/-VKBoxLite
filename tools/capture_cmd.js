#!/usr/bin/env node
// tools/capture_cmd.js —— 抓设备 command 面上的原始下行帧（不回执、不改状态）
//
// 用途：设备收到帧却"ignore"时，用它看平台到底发的是什么 operation / 什么形状。
//
// ⚠️ MQTT 用设备的 clientId：连上去会把设备顶掉，设备会重连并反向顶掉本工具。
//   实测设备重连只要 ~80ms（backoff=1），单次连接基本抢不到。所以默认【循环模式】：
//   被顶掉就立刻重连。设备每被顶一次，它自己的退避就翻倍（1→2→4→8→…→300s），
//   几轮之后会话就长期归本工具了 —— 这时平台发的帧才抓得到。
//   （单次模式用 --once。）
//
//   node tools/capture_cmd.js --seconds 60 --token <Admin-Token> --reconcile 5
//   node tools/capture_cmd.js --seconds 30 --once
//   node tools/capture_cmd.js --seconds 30 --clientid <别的 clientId>   (试 ACL)

const fs = require("fs");
const path = require("path");
const { MqttWs } = require("./lib/mqttws");

const argv = process.argv.slice(2);
function arg(n, d) { const i = argv.indexOf(n); return i >= 0 && argv[i + 1] ? argv[i + 1] : d; }
const has = (n) => argv.indexOf(n) >= 0;

const FILE = arg("--file", path.join(__dirname, "..", ".local", "pair_VL20261012001.json"));
const SECONDS = Number(arg("--seconds", "30"));
const TOKEN = arg("--token", "");
const RECONCILE = arg("--reconcile", "");
const HOST = arg("--host", "https://dz.voltkun.com");
const CLIENT_ID = arg("--clientid", "");
const HOLD = Number(arg("--hold", "4000"));
const ONCE = has("--once");
const OUT = arg("--out", path.join(__dirname, "..", ".local", "capture_cmd.log"));

const cred = JSON.parse(fs.readFileSync(FILE, "utf8"));
const base = "$vkbox/v1/b/" + cred.bindingId + "/c/" + cred.credentialVersion;
const ts = () => new Date().toISOString().slice(11, 23);
const log = (s) => { console.log(s); try { fs.appendFileSync(OUT, s + "\n"); } catch (e) {} };
try { fs.writeFileSync(OUT, ""); } catch (e) {}

async function reconcile(gw) {
  const r = await fetch(HOST + "/prod-api/devcom/config-sync/gateways/" + gw + "/reconcile", {
    method: "POST",
    headers: { "Content-Type": "application/json", Authorization: "Bearer " + TOKEN },
  });
  const t = await r.text();
  log(ts() + " RECONCILE " + r.status + " " + t.slice(0, 300));
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function session(n) {
  const c = new MqttWs();
  let closed = false;
  const done = new Promise((r) => { c.onClose = (code, reason) => { closed = true; log(ts() + " 连接关闭 " + code + " " + (reason || "")); r(); }; });
  c.onPub = (topic, payload) => {
    log(ts() + " << " + topic + " " + payload.length + "B");
    log(payload);
    log(ts() + " ---");
  };
  try {
    await c.connect({ url: cred.url, clientId: CLIENT_ID || cred.clientId, username: cred.username, password: cred.secret, clean: false, keepalive: 600 });
  } catch (e) {
    log(ts() + " CONNACK 失败: " + e.message);
    return;
  }
  log(ts() + " CONNACK ok #" + n + " clientId=" + (CLIENT_ID || cred.clientId));
  for (const t of [base + "/command", "$vkbox/v1/b/" + cred.bindingId + "/#"]) {
    if (closed) break;
    try { const rc = await c.subscribe(t, 1); log(ts() + " SUB " + t + " rc=" + rc); }
    catch (e) { log(ts() + " SUB " + t + " 失败: " + e.message); }
  }
  if (TOKEN && RECONCILE && !closed) {
    try { await reconcile(RECONCILE); } catch (e) { log(ts() + " RECONCILE 失败 " + String(e)); }
  }
  await Promise.race([done, sleep(HOLD)]);
  if (!closed) { try { c.close(); } catch (e) {} await Promise.race([done, sleep(300)]); }
}

(async () => {
  const end = Date.now() + SECONDS * 1000;
  let n = 0;
  while (Date.now() < end) {
    n++;
    await session(n);
    if (ONCE) break;
  }
  log(ts() + " 结束, 共 " + n + " 次连接");
  process.exit(0);
})().catch((e) => { log("FAIL: " + e.message); process.exit(1); });
