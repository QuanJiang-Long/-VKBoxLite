#!/usr/bin/env node
// tools/frame_probe.js —— 用设备凭据往指定 topic 发一条任意 JSON 帧（试探平台）。
//
// 用途：平台侧"回执/声明"到底认哪种形状没有文档，只能拿设备身份发几条试。
// ⚠️ 用的是设备的 clientId —— 会把设备顶下线几秒，设备自己会重连。
//
//   node tools/frame_probe.js --topic request --kind register --props 60
//   node tools/frame_probe.js --topic request --kind report --gen 9 --rev 9 --applied 5
//   node tools/frame_probe.js --topic result  --kind result --request <id> --gen 9
//   node tools/frame_probe.js --topic request --json '{"operation":"x","payload":{}}'

const fs = require("fs");
const path = require("path");
const { MqttWs } = require("./lib/mqttws");

const argv = process.argv.slice(2);
function arg(n, d) { const i = argv.indexOf(n); return i >= 0 && argv[i + 1] ? argv[i + 1] : d; }

const FILE = arg("--file", path.join(__dirname, "..", ".local", "pair_VL20261012001.json"));
const TOPIC = arg("--topic", "request");
const KIND = arg("--kind", "report");
const RAW = arg("--json", "");
const RAWFILE = arg("--json-file", "");
const REQ = arg("--request", "rq-" + Date.now().toString(36));
const NPROPS = Number(arg("--props", "60"));
const GEN = arg("--gen", "");
const REV = arg("--rev", "");
const APPLIED = arg("--applied", "");
const OWNER = arg("--owner", "platform");
const SOURCE = arg("--source", "platform");
const NODEKEY = arg("--nodekey", "nk-1");
const SLAVE = Number(arg("--slave", "1"));
const WAIT = Number(arg("--wait", "2500"));

const cred = JSON.parse(fs.readFileSync(FILE, "utf8"));
const base = "$vkbox/v1/b/" + cred.bindingId + "/c/" + cred.credentialVersion;
const ts = () => new Date().toISOString().slice(11, 23);

function props(n) {
  const out = [];
  for (let i = 1; i <= n; i++) {
    out.push({
      id: "A" + i, name: "A" + i, dataType: "uint16",
      modbus: { slave: SLAVE, address: i - 1, functionCode: 3, quantity: 1, dataType: "uint16" },
    });
  }
  return out;
}

function build() {
  const now = Math.floor(Date.now() / 1000);
  const env = (operation, payload) => ({
    protocolVersion: 1,
    requestId: REQ,
    bindingId: cred.bindingId,
    credentialVersion: cred.credentialVersion,
    operation,
    issuedAt: now, expiresAt: now + 300,
    payload,
  });
  if (RAWFILE) return JSON.parse(fs.readFileSync(RAWFILE, "utf8"));
  if (RAW) return JSON.parse(RAW);

  if (KIND === "register") {
    const p = props(NPROPS);
    const rev = require("crypto").createHash("sha256").update(JSON.stringify(p)).digest("hex");
    return env("node.register", {
      nodes: [{
        nodeKey: NODEKEY,
        deviceName: "从站1",
        endpoint: { commName: "rtu1", slaveAddr: String(SLAVE) },
        source: SOURCE, owner: OWNER, acquisition: "active",
        capabilities: ["telemetry", "write"],
        revision: rev,
        model: { tslName: "VKBox-Lite-60", modelKey: NODEKEY, revision: rev, properties: p },
      }],
    });
  }
  if (KIND === "report") {
    const p = { reportedRevision: Number(REV || 0), appliedVersion: Number(APPLIED || 0) };
    if (GEN !== "") { p.generation = Number(GEN); p.ackedGeneration = Number(GEN); }
    return env("config.report", p);
  }
  // result
  const f = {
    protocolVersion: 1,
    requestId: REQ,
    bindingId: cred.bindingId,
    credentialVersion: cred.credentialVersion,
    operation: arg("--op", "config.apply"),
    status: "applied", code: "OK",
    appliedVersion: Number(APPLIED || 0),
    actualRevision: Number(REV || 0),
    payload: { outcome: "applied", failureDetail: "" },
  };
  if (GEN !== "") { f.generation = Number(GEN); f.payload.generation = Number(GEN); f.payload.ackedGeneration = Number(GEN); }
  return f;
}

(async () => {
  const c = new MqttWs();
  c.onClose = (code, reason) => console.log(ts(), "连接关闭", code, reason || "");
  c.onPub = (topic, payload) => {
    console.log(ts(), "<<", topic, payload.length + "B");
    console.log(payload.slice(0, 1200));
  };
  await c.connect({ url: cred.url, clientId: cred.clientId, username: cred.username, password: cred.secret, clean: false, keepalive: 600 });
  console.log(ts(), "CONNACK ok");

  const frame = build();
  const body = JSON.stringify(frame);
  const topic = base + "/" + TOPIC;
  console.log(ts(), "pub " + topic + " " + Buffer.byteLength(body) + "B");
  console.log(body.slice(0, 600));
  await c.publish(topic, body, 1);

  await new Promise((r) => setTimeout(r, WAIT));
  c.close();
  setTimeout(() => process.exit(0), 300);
})().catch((e) => { console.log("FAIL:", e.message); process.exit(1); });
