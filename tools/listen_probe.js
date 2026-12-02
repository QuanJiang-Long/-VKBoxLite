#!/usr/bin/env node
// 挂在正式连接上等平台下发（config.apply 等），收到就打印并回执。
//
//   node tools/listen_probe.js --minutes 10
//   node tools/listen_probe.js --file .local/pair_VL20061117001.json
//
// 每收到一帧 command：打印全文；如果是 config.apply，自动回 applied 到 .../result。
// 日志同时写 stdout，便于重定向到文件。

const fs = require("fs");
const path = require("path");
const { MqttWs } = require("./lib/mqttws");

const argv = process.argv.slice(2);
function arg(n, d) { const i = argv.indexOf(n); return i >= 0 && argv[i + 1] ? argv[i + 1] : d; }
const FILE = arg("--file", path.join(__dirname, "..", ".local", "pair_VL20061117001.json"));
const MINUTES = Number(arg("--minutes", "10"));
const REV = Number(arg("--rev", "0"));

const cred = JSON.parse(fs.readFileSync(FILE, "utf8"));
const base = "$vkbox/v1/b/" + cred.bindingId + "/c/" + cred.credentialVersion;
const ts = () => new Date().toISOString().slice(11, 23);

(async () => {
  const c = new MqttWs();
  c.onClose = (code, reason) => console.log(ts(), "连接关闭", code, reason || "");
  c.onPub = async (topic, payload) => {
    console.log(ts(), "<<", topic, payload.length + "B");
    console.log(payload);
    if (!topic.endsWith("/command")) return;
    let msg = null;
    try { msg = JSON.parse(payload); } catch (e) { console.log(ts(), "非 JSON 命令，忽略"); return; }
    if (msg.operation !== "config.apply") {
      console.log(ts(), "命令", msg.operation, "（暂不处理）");
      return;
    }
    const p = msg.payload || {};
    const snap = p.configSnapshot || {};
    const result = {
      protocolVersion: 1,
      requestId: msg.requestId,
      bindingId: msg.bindingId,
      credentialVersion: msg.credentialVersion,
      operation: "config.apply",
      status: "applied",
      code: "OK",
      appliedVersion: p.targetVersion || 0,
      actualRevision: p.baseRevision || 0,
      payload: { outcome: "applied", failureDetail: "" },
    };
    console.log(ts(), "config.apply 收到: targetVersion=" + p.targetVersion +
      " baseRevision=" + p.baseRevision + " takeover=" + p.takeover +
      " commInterfaces=" + ((snap.commInterfaces && snap.commInterfaces.length) || 0) +
      " devices=" + ((snap.devices && snap.devices.length) || 0) +
      " tslProps=" + ((snap.tsl && snap.tsl.properties && snap.tsl.properties.length) || 0));
    await c.publish(base + "/result", JSON.stringify(result), 1);
    console.log(ts(), ">> result applied (requestId=" + msg.requestId + ")");
  };

  await c.connect({ url: cred.url, clientId: cred.clientId, username: cred.username, password: cred.secret, clean: false, keepalive: 1200 });
  console.log(ts(), "CONNACK ok  clientId=" + cred.clientId);
  for (const t of [base + "/command", base + "/response"]) {
    const rc = await c.subscribe(t, 1);
    console.log(ts(), "SUBSCRIBE " + t + " → rc=" + rc + (rc === 0x80 ? " (被拒!)" : ""));
  }
  if (argv.includes("--wild")) {
    for (const t of [base + "/c/+/command", "$vkbox/v1/b/" + cred.bindingId + "/#", "$vkbox/v1/b/+/c/+/command"]) {
      try {
        const rc = await c.subscribe(t, 1);
        console.log(ts(), "SUBSCRIBE " + t + " → rc=" + rc + (rc === 0x80 ? " (被拒)" : ""));
      } catch (e) { console.log(ts(), "SUBSCRIBE " + t + " 失败: " + e.message); }
    }
  }
  if (argv.includes("--report")) {
    const now = Math.floor(Date.now() / 1000);
    const frame = {
      protocolVersion: 1, requestId: "rq-report-" + Date.now().toString(36),
      bindingId: cred.bindingId, credentialVersion: cred.credentialVersion,
      operation: "config.report", issuedAt: now, expiresAt: now + 300,
      payload: { preconfigurationSupported: true, actualRevision: REV, appliedVersion: REV, resources: [], generation: 0 },
    };
    await c.publish(base + "/request", JSON.stringify(frame), 1);
    console.log(ts(), ">> config.report 已发，等回包");
  }
  console.log(ts(), "已订阅，等 " + MINUTES + " 分钟…");

  const ping = setInterval(() => { try { c.ws.send(Buffer.from([0xC0, 0x00])); } catch (e) { } }, 30000);
  setTimeout(() => {
    clearInterval(ping);
    console.log(ts(), "到时退出");
    c.close();
    setTimeout(() => process.exit(0), 300);
  }, MINUTES * 60000);
})().catch((e) => { console.log("FAIL:", e.message); process.exit(1); });
