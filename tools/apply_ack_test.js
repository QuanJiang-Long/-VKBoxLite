#!/usr/bin/env node
// tools/apply_ack_test.js —— 收到 config.apply 后按指定变体回 result，用来确定
//   平台到底按哪个字段更新 lastAckedGeneration / syncState。
//
// 背景(2026-12-08): PC 按文档回 result(appliedVersion=targetVersion,
//   actualRevision=baseRevision) 平台侧 lastAckedGeneration 仍是 0。文档示例里
//   actualRevision 恰好等于"应用后的新版本"(baseRevision=0 -> actualRevision=1)，
//   所以 actualRevision 的取值是首要嫌疑。
//
// ⚠️ 平台按 requestId 幂等: 同一个 requestId 只认第一条 result。每个变体都要
//   重新 release + takeover 拿新的 requestId。
//
// 用法:
//   node tools/apply_ack_test.js --rev base|plus1|target|zero --gen node|none|payload --topic result|both
//   node tools/apply_ack_test.js --rev target --gen none --topic result

const fs = require("fs");
const path = require("path");
const { MqttWs } = require("./lib/mqttws");

const argv = process.argv.slice(2);
function arg(n, d) { const i = argv.indexOf("--" + n); return i >= 0 && argv[i + 1] ? argv[i + 1] : d; }
const FILE = arg("file", path.join(__dirname, "..", ".local", "pair_VL20261012001.json"));
const REVMODE = arg("rev", "plus1");     // base | plus1 | target | zero
const GENMODE = arg("gen", "node");      // node | none | payload
const TOPIC = arg("topic", "result");    // result | both
const NODE_GEN = Number(arg("nodegen", "0"));
const WAIT = Number(arg("wait", "4000"));

const cred = JSON.parse(fs.readFileSync(FILE, "utf8"));
const BASE = "$vkbox/v1/b/" + cred.bindingId + "/c/" + cred.credentialVersion;
const ts = () => new Date().toISOString().slice(11, 23);

const c = new MqttWs();
let acked = false;
c.onClose = (code, reason) => { if (!acked) console.log(ts(), "连接关闭", code, reason || ""); };
c.onPub = (topic, payload) => {
  let j = null;
  try { j = JSON.parse(payload); } catch (e) { return; }
  if (j.operation !== "config.apply") return;
  const p = j.payload || {};
  const base = Number(p.baseRevision || 0);
  const target = Number(p.targetVersion || 0);
  let rev;
  if (REVMODE === "base") rev = base;
  else if (REVMODE === "target") rev = target;
  else if (REVMODE === "zero") rev = 0;
  else rev = base + 1;
  const gen = GENMODE === "node" ? NODE_GEN : (GENMODE === "payload" ? Number(p.generation || 0) : null);
  const frame = {
    protocolVersion: 1,
    requestId: j.requestId,
    bindingId: cred.bindingId,
    credentialVersion: cred.credentialVersion,
    operation: "config.apply",
    status: "applied",
    code: "OK",
    appliedVersion: target,
    actualRevision: rev,
    payload: { outcome: "applied", failureDetail: "" },
  };
  if (gen !== null) { frame.generation = gen; frame.payload.generation = gen; }
  const body = JSON.stringify(frame);
  console.log(ts(), "apply req=" + j.requestId + " target=" + target + " base=" + base
    + " -> rev=" + rev + " gen=" + (gen === null ? "none" : gen) + " topic=" + TOPIC);
  console.log("   " + body);
  const send = async () => {
    await c.publish(BASE + "/result", body, 1);
    if (TOPIC === "both") await c.publish(BASE + "/response", body, 1);
    acked = true;
    console.log(ts(), "已发 result" + (TOPIC === "both" ? " + response" : ""));
  };
  send();
};

(async () => {
  console.log("variant rev=" + REVMODE + " gen=" + GENMODE + "(" + NODE_GEN + ") topic=" + TOPIC);
  await c.connect({ url: cred.url, clientId: cred.clientId, username: cred.username, password: cred.secret, clean: false, keepalive: 600 });
  console.log(ts(), "CONNACK ok");
  await c.subscribe(BASE + "/command", 1);
  console.log(ts(), "READY (等 config.apply, " + (WAIT / 1000) + "s 后退出)");
  await new Promise((r) => setTimeout(r, WAIT));
  c.close();
  setTimeout(() => process.exit(0), 300);
})().catch((e) => { console.log("FAIL:", e.message); process.exit(1); });
