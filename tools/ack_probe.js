#!/usr/bin/env node
// tools/ack_probe.js —— 用设备凭据替设备发一条 result 回执，试探平台认哪种形状。
//
// 背景：设备 config.apply 落盘成功并回了 result，平台 node 却一直是
//   lastAckedGeneration=0 / syncState=pending_remote。平台到底看回执里的
//   哪个字段（operation? generation? payload.generation?）没有文档，只能实测。
//
// ⚠️ 用的是设备的 clientId —— 会把设备顶下线几秒，设备自己会重连。
//
//   node tools/ack_probe.js --request <requestId> --op semantic.apply
//   node tools/ack_probe.js --request <id> --op config.apply --gen 9
//   node tools/ack_probe.js --request <id> --op config.apply --pgen 9 --rev 0

const fs = require("fs");
const path = require("path");
const { MqttWs } = require("./lib/mqttws");

const argv = process.argv.slice(2);
function arg(n, d) { const i = argv.indexOf(n); return i >= 0 && argv[i + 1] ? argv[i + 1] : d; }

const FILE = arg("--file", path.join(__dirname, "..", ".local", "pair_VL20261012001.json"));
const REQ = arg("--request", "");
const OP = arg("--op", "config.apply");
const STATUS = arg("--status", "applied");
const APPLIED = Number(arg("--applied", "5"));
const REV = Number(arg("--rev", "0"));
const GEN = arg("--gen", "");
const PGEN = arg("--pgen", "");
const WAIT = Number(arg("--wait", "2500"));

if (!REQ) { console.log("FAIL: 要 --request <requestId>"); process.exit(2); }

const cred = JSON.parse(fs.readFileSync(FILE, "utf8"));
const base = "$vkbox/v1/b/" + cred.bindingId + "/c/" + cred.credentialVersion;
const ts = () => new Date().toISOString().slice(11, 23);

(async () => {
  const c = new MqttWs();
  c.onClose = (code, reason) => console.log(ts(), "连接关闭", code, reason || "");
  c.onPub = (topic, payload) => {
    console.log(ts(), "<<", topic, payload.length + "B");
    console.log(payload.slice(0, 1200));
  };
  await c.connect({ url: cred.url, clientId: cred.clientId, username: cred.username, password: cred.secret, clean: false, keepalive: 600 });
  console.log(ts(), "CONNACK ok");

  const frame = {
    protocolVersion: 1,
    requestId: REQ,
    bindingId: cred.bindingId,
    credentialVersion: cred.credentialVersion,
    operation: OP,
    status: STATUS,
    code: STATUS === "applied" ? "OK" : "APPLY_FAILED",
    appliedVersion: APPLIED,
    actualRevision: REV,
    payload: { outcome: STATUS, failureDetail: "" },
  };
  if (GEN !== "") frame.generation = Number(GEN);
  if (PGEN !== "") frame.payload.generation = Number(PGEN);

  const body = JSON.stringify(frame);
  console.log(ts(), "result op=" + OP + " req=" + REQ + (GEN !== "" ? " gen=" + GEN : "") + (PGEN !== "" ? " pgen=" + PGEN : "") + " " + Buffer.byteLength(body) + "B");
  console.log(body);
  await c.publish(base + "/result", body, 1);

  await new Promise((r) => setTimeout(r, WAIT));
  c.close();
  setTimeout(() => process.exit(0), 300);
})().catch((e) => { console.log("FAIL:", e.message); process.exit(1); });
