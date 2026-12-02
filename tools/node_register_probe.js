#!/usr/bin/env node
// 只发 node.register，用来试 owner/source/acquisition 的不同取值。
// 平台 config-sync 会按这些字段决定点位"归谁"，从而决定要不要在
// config.apply 的 deviceTSL 里下发。
//
//   node tools/node_register_probe.js --owner platform --source platform
//   node tools/node_register_probe.js --owner local --source manual
//
// 发完到平台 /prod-api/devcom/config-sync/nodes?productId=185 看
// platformOwned / gatewayOwned / unowned 三个数怎么变。

const fs = require("fs");
const path = require("path");
const { MqttWs } = require("./lib/mqttws");

const argv = process.argv.slice(2);
function arg(n, d) { const i = argv.indexOf(n); return i >= 0 && argv[i + 1] ? argv[i + 1] : d; }

const FILE = arg("--file", path.join(__dirname, "..", ".local", "pair_VL20061117001.json"));
const OWNER = arg("--owner", "platform");
const SOURCE = arg("--source", "platform");
const ACQ = arg("--acq", "active");
const NPROPS = Number(arg("--props", "60"));
const SLAVE = Number(arg("--slave", "1"));
const NODEKEY = arg("--nodekey", "nk-1");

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

(async () => {
  const c = new MqttWs();
  c.onPub = (topic, payload) => {
    console.log(ts(), "<<", topic);
    console.log(payload.slice(0, 1200));
  };
  await c.connect({ url: cred.url, clientId: cred.clientId, username: cred.username, password: cred.secret, clean: false, keepalive: 600 });
  console.log(ts(), "CONNACK ok");

  const p = props(NPROPS);
  const rev = require("crypto").createHash("sha256").update(JSON.stringify(p)).digest("hex");
  const now = Math.floor(Date.now() / 1000);
  const frame = {
    protocolVersion: 1,
    requestId: "rq-reg-" + Date.now().toString(36),
    bindingId: cred.bindingId,
    credentialVersion: cred.credentialVersion,
    operation: "node.register",
    issuedAt: now, expiresAt: now + 300,
    payload: {
      nodes: [{
        nodeKey: NODEKEY,
        deviceName: "从站1",
        endpoint: { commName: "rtu1", slaveAddr: String(SLAVE) },
        source: SOURCE, owner: OWNER, acquisition: ACQ,
        capabilities: ["telemetry", "write"],
        revision: rev,
        model: { tslName: "VKBox-Lite-60", modelKey: NODEKEY, revision: rev, properties: p },
      }],
    },
  };
  const body = JSON.stringify(frame);
  console.log(ts(), "node.register owner=" + OWNER + " source=" + SOURCE + " acq=" + ACQ + " props=" + NPROPS + " " + Buffer.byteLength(body) + "B");
  await c.publish(base + "/request", body, 1);
  await new Promise((r) => setTimeout(r, 2500));
  c.close();
  setTimeout(() => process.exit(0), 300);
})().catch((e) => { console.log("FAIL:", e.message); process.exit(1); });
