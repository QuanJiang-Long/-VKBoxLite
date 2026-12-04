#!/usr/bin/env node
// 完整配对 + 数据面探针（电脑直连平台，不经过设备）。
//
//   node tools/pair_probe.js                 # 全流程：claim→prepare→activate→report→register→telemetry→receipt
//   node tools/pair_probe.js --sn VL20061117001
//   node tools/pair_probe.js --props 60      # node.register 带多少个点（默认 60）
//   node tools/pair_probe.js --no-register   # 跳过 node.register
//
// 凭证落盘在 %TEMP%\vkboxlite_pair_<sn>.json（不进仓库）。
// 注意：activate 会把 SN 正式绑定到这套凭证。

const https = require("https");
const fs = require("fs");
const os = require("os");
const path = require("path");
const crypto = require("crypto");
const { MqttWs } = require("./lib/mqttws");

const argv = process.argv.slice(2);
function arg(n, d) { const i = argv.indexOf(n); return i >= 0 && argv[i + 1] ? argv[i + 1] : d; }
const SN = arg("--sn", "VL20061117001");
const HOST = arg("--host", "dz.voltkun.com");
const NPROPS = Number(arg("--props", "60"));
const SKIP_REG = argv.includes("--no-register");
const CRED_FILE = path.join(os.tmpdir(), "vkboxlite_pair_" + SN + ".json");

const now = () => Math.floor(Date.now() / 1000);
const rid = (p) => "rq-" + p + "-" + Date.now().toString(36) + Math.random().toString(36).slice(2, 5);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function claim(sn) {
  return new Promise((resolve, reject) => {
    const body = JSON.stringify({ sn });
    const req = https.request({
      host: HOST, path: "/prod-api/iot/gateway/activation/claim", method: "POST",
      headers: { "Content-Type": "application/json", "Content-Length": Buffer.byteLength(body) },
      timeout: 15000,
    }, (res) => {
      let b = "";
      res.on("data", (d) => (b += d));
      res.on("end", () => {
        let j; try { j = JSON.parse(b); } catch (e) { return reject(new Error("claim 非 JSON: " + b.slice(0, 200))); }
        if (!(j.data && j.data.ticketInfoJson)) return reject(new Error("claim 失败: " + JSON.stringify(j).slice(0, 300)));
        resolve(JSON.parse(j.data.ticketInfoJson));
      });
    });
    req.on("timeout", () => req.destroy(new Error("claim timeout")));
    req.on("error", reject);
    req.end(body);
  });
}

// 连上、订阅 reply、发一帧、等 reply
async function rpc(url, clientId, user, pass, subTopic, reqTopic, frame, label, clean) {
  const c = new MqttWs();
  const replies = [];
  c.onPub = (t, p) => { console.log("  <<", t.split("/").slice(-1)[0], p.length + "B"); replies.push(p); };
  await c.connect({ url, clientId, username: user, password: pass, clean: clean !== false });
  await c.subscribe(subTopic, 1);
  const t0 = Date.now();
  await c.publish(reqTopic, JSON.stringify(frame), 1);
  for (let i = 0; i < 100 && replies.length === 0; i++) await sleep(100);
  const dt = Date.now() - t0;
  c.close();
  await sleep(150);
  if (!replies.length) throw new Error(label + ": 10s 无回包");
  console.log("  " + label + " 回包 " + dt + "ms");
  return JSON.parse(replies[replies.length - 1]);
}

function envelope(op, bindingId, credVer, payload, ttl) {
  const t = now();
  return {
    protocolVersion: 1, requestId: rid(op.replace(/\./g, "-")),
    bindingId: bindingId || "", credentialVersion: credVer || 0,
    operation: op, issuedAt: t, expiresAt: t + (ttl || 300), payload: payload || {},
  };
}

function props(n, minimal) {
  const out = [];
  for (let i = 1; i <= n; i++) {
    if (minimal) {
      out.push({
        id: "A" + i, name: "A" + i, dataType: "uint16",
        modbus: { slave: 1, address: i - 1, functionCode: 3, quantity: 1, dataType: "uint16" },
      });
    } else {
      out.push({
        id: "A" + i, name: "A" + i, dataType: "uint16", valueType: "integer",
        unit: "", decimals: 0, source: "manual",
        modbus: {
          slave: 1, address: i - 1, functionCode: 3, quantity: 1,
          dataType: "uint16", byteOrder: "AB", signed: false, scale: 1, offset: 0,
        },
      });
    }
  }
  return out;
}

function regFrame(cred, p) {
  const rev = crypto.createHash("sha256").update(JSON.stringify(p)).digest("hex");
  return JSON.stringify(envelope("node.register", cred.bindingId, cred.credentialVersion, {
    nodes: [{
      nodeKey: "nk-1", deviceName: "从站1",
      endpoint: { commName: "rtu1", slaveAddr: "1" },
      source: "manual", owner: "local", acquisition: "active",
      capabilities: ["telemetry", "write"],
      revision: rev,
      model: { tslName: "VKBox-Lite-60", modelKey: "nk-1", revision: rev, properties: p },
    }],
  }));
}

(async () => {
  let cred = null;
  if (fs.existsSync(CRED_FILE)) {
    cred = JSON.parse(fs.readFileSync(CRED_FILE, "utf8"));
    console.log("复用已保存凭证:", CRED_FILE, "bindingId=" + cred.bindingId);
  }

  // ---- 1. claim + prepare ----
  if (!cred) {
    const t = await claim(SN);
    console.log("claim ok: ticket=" + t.ticketId + " expiresIn=" + (t.expiresAt - now()) + "s  broker=" + t.brokerUrl);
    const url = t.brokerUrl;
    const ex = "ex-" + Date.now().toString(36) + Math.random().toString(36).slice(2, 7);
    const rep = "$vkbox/v1/pair/" + t.ticketId + "/" + ex + "/reply";
    const req = "$vkbox/v1/pair/" + t.ticketId + "/" + ex + "/request";
    const r = await rpc(url, "vkpair-" + t.ticketId + "-" + ex, "tkt_" + t.ticketId, t.ticketSecret,
      rep, req, envelope("prepare", "", 0, { expectedSn: SN }), "prepare");
    if (r.code !== "OK") throw new Error("prepare 失败: " + JSON.stringify(r));
    cred = {
      sn: SN, url: r.payload.brokerUrl, bindingId: r.payload.bindingId,
      credentialVersion: r.payload.credentialVersion, clientId: r.payload.clientId,
      username: r.payload.username, secret: r.payload.secret,
      gatewayAssetId: r.payload.gatewayAssetId, active: false,
    };
    console.log("prepare ok: bindingId=" + cred.bindingId + " assetId=" + cred.gatewayAssetId +
      " clientId=" + cred.clientId + " user=" + cred.username);
  }

  // ---- 2. activate ----
  if (!cred.active) {
    const respT = "$vkbox/v1/b/" + cred.bindingId + "/c/" + cred.credentialVersion + "/response";
    const reqT = "$vkbox/v1/b/" + cred.bindingId + "/c/" + cred.credentialVersion + "/request";
    const r = await rpc(cred.url, cred.clientId, cred.username, cred.secret, respT, reqT,
      envelope("activate", cred.bindingId, cred.credentialVersion, {}), "activate");
    console.log("activate:", r.status, r.code, JSON.stringify(r.payload));
    if (r.code !== "OK") throw new Error("activate 失败");
    cred.active = true;
    fs.writeFileSync(CRED_FILE, JSON.stringify(cred, null, 2));
    console.log("凭证已存:", CRED_FILE);
  }

  // ---- 3. 正式连接 ----
  // --pair-only: 只做 claim/prepare/activate, 不代设备发 config.report/
  //   node.register/telemetry —— 真机跑的时候那些帧由设备自己发,
  //   PC 抢先发会让平台那边出现两份节点档案(PC 造的 A1..A60 和设备造的)。
  if (argv.includes("--pair-only")) {
    console.log("--pair-only: 只配对, 不代设备发帧");
    process.exit(0);
  }
  const c = new MqttWs();
  const inbox = [];
  c.onPub = (topic, payload) => {
    inbox.push({ topic, payload });
    const short = topic.split("/").slice(-2).join("/");
    console.log("  << [" + short + "] " + payload.length + "B " + payload);
  };
  const base = "$vkbox/v1/b/" + cred.bindingId + "/c/" + cred.credentialVersion;
  await c.connect({ url: cred.url, clientId: cred.clientId, username: cred.username, password: cred.secret, clean: false });
  console.log("正式连接 CONNACK ok (cleanSession=false)");
  await c.subscribe(base + "/response", 1);
  await c.subscribe(base + "/command", 1);
  console.log("订阅 response + command ok");

  // ---- 4. config.report ----
  await c.publish(base + "/request", JSON.stringify(envelope("config.report", cred.bindingId, cred.credentialVersion,
    { preconfigurationSupported: true, actualRevision: 0, appliedVersion: 0, resources: [], generation: 0 })), 1);
  await sleep(1500);

  // ---- 5. node.register ----
  if (!SKIP_REG) {
    const minimal = argv.includes("--minimal");
    const splitAt = Number(arg("--split", "0"));
    if (splitAt > 0) {
      const s1 = regFrame(cred, props(splitAt, minimal));
      console.log("node.register 第1段: " + splitAt + " properties, " + Buffer.byteLength(s1) + "B");
      await c.publish(base + "/request", s1, 1);
      await sleep(2000);
    }
    const s = regFrame(cred, props(NPROPS, minimal));
    console.log("node.register: " + NPROPS + " properties" + (minimal ? " (minimal)" : "") + ", payload " + Buffer.byteLength(s) + "B");
    await c.publish(base + "/request", s, 1);
    await sleep(2500);
  }

  // ---- 6. telemetry ----
  const tms = Date.now();
  const items = [];
  for (let i = 1; i <= Math.min(NPROPS, 60); i++) items.push({ id: "A" + i, value: i, sampledAt: tms, quality: "good" });
  const tel = JSON.stringify({
    protocolVersion: 1, bindingId: cred.bindingId, messageId: "msg-" + Date.now().toString(36),
    nodeKey: "nk-1", items,
  });
  console.log("telemetry: " + items.length + " items, payload " + Buffer.byteLength(tel) + "B");
  await c.publish(base + "/telemetry/nk-1", tel, 1);
  await sleep(1500);

  // ---- 7. receipt.query ----
  await c.publish(base + "/request", JSON.stringify(envelope("receipt.query", cred.bindingId, cred.credentialVersion, {})), 1);
  await sleep(2000);

  c.close();
  console.log("\n收件箱 " + inbox.length + " 条");
  await sleep(200);
  process.exit(0);
})().catch((e) => { console.log("FAIL:", e.message); process.exit(1); });
