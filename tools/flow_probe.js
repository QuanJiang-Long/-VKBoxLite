#!/usr/bin/env node
// tools/flow_probe.js —— 按《第三方 Modbus RTU 网关接入 dz.voltkun.com》文档，用设备
//   的【正式凭证】在 PC 上把"上线流程"跑一遍，打印平台每一条应答原文。
//
// 为什么要有它(2026-12-08):
//   豆包那边用手工 MQTTX 把这条流程跑通了(旧设备 VL20061117002)。我们固件这边
//   config.report 发的却是【平台应答的键】(reportedRevision/desiredVersion/…),
//   文档要求的是【设备请求的键】(actualRevision/preconfigurationSupported/
//   resources/generation) —— 平台侧 reportedRevision/declaredRevision 一直是
//   空的。先在 PC 上验证"改对字段后平台会认", 再动固件(省掉反复烧录)。
//
// ⚠️ 用的是设备的 clientId: 跑之前必须让设备【让开这条会话】
//   (W:MODE=manual 之后设备走手动档, 平台档那条连接就断了)
//
// 用法:
//   node tools/flow_probe.js                     # 自动: 对齐平台节点(无需设备让开)
//   node tools/flow_probe.js --set-platform      # 反查平台节点当前状态(用平台 API)
//
//   node tools/flow_probe.js --report --rev 1001 --applied 19 --gen 19
//   node tools/flow_probe.js --receipt
//   node tools/flow_probe.js --telemetry --node nk-1 --value 12.5 --id A1
//   node tools/flow_probe.js --listen --ack      # 等 config.apply, 收到就回 result
//
// 参数:
//   --file  .local/pair_VL20261012001.json
//   --wait  每条 RPC 等应答的毫秒数(默认 8000)
//   --listen 监听 command 的秒数(默认 0 = 不等)

const fs = require("fs");
const path = require("path");
const { MqttWs } = require("./lib/mqttws");

const argv = process.argv.slice(2);
function has(n) { return argv.includes("--" + n); }
function arg(n, d) { const i = argv.indexOf("--" + n); return i >= 0 && argv[i + 1] ? argv[i + 1] : d; }
function num(n, d) { const v = arg(n, ""); return v === "" ? d : Number(v); }

const FILE = arg("file", path.join(__dirname, "..", ".local", "pair_VL20261012001.json"));
const WAIT = num("wait", 8000);
const LISTEN = num("listen", 0);

const DO_REPORT = has("report") || argv.length === 0 || (!has("receipt") && !has("telemetry") && !has("listen") && !has("register"));
const DO_REGISTER = has("register");
const DO_TELEMETRY = has("telemetry");
const DO_RECEIPT = has("receipt");
const DO_LISTEN = has("listen");
const DO_ACK = has("ack");

const REV = num("rev", 1001);
const APPLIED = num("applied", 19);
const GEN = num("gen", 19);
const NODE = arg("node", "nk-1");
const ADDRBASE = num("addrbase", 0);   // 0 = 文档口径(address 0 基); 1 = 老手动表口径
const TSLTYPE = arg("tsltype", "integer"); // 平台快照里属性级 dataType
const MBTYPE = arg("mbtype", "ushort");    // modbus.dataType
const T_ID = arg("id", "A1");
const T_VAL = num("value", 12.5);

const cred = JSON.parse(fs.readFileSync(FILE, "utf8"));
const BASE = "$vkbox/v1/b/" + cred.bindingId + "/c/" + cred.credentialVersion;
const ts = () => new Date().toISOString().slice(11, 23);
const now = () => Math.floor(Date.now() / 1000);
let seq = 0;
const RUN = Date.now().toString(36).slice(-5);
const nid = (p) => p + "-" + RUN + "-" + (++seq).toString().padStart(2, "0");

const pend = new Map();   // requestId -> {resolve, op}
const all = [];

// --dotid: 故意用带点的 requestId(2026-12-08 真机复现用) —— 平台会回
//   rejected/INVALID_MESSAGE + "requestId 非法 (合同 idCharset)"。
const DOTID = has("dotid");

function rpc(op, payload) {
  const reqId = DOTID ? nid("rq-" + op) : nid("rq-" + op.replace(/\./g, "-"));
  const body = JSON.stringify({
    protocolVersion: 1,
    requestId: reqId,
    bindingId: cred.bindingId,
    credentialVersion: cred.credentialVersion,
    operation: op,
    issuedAt: now(),
    expiresAt: now() + 300,
    payload: payload || {},
  });
  return new Promise((resolve) => {
    const timer = setTimeout(() => { pend.delete(reqId); resolve({ timeout: true, reqId }); }, WAIT);
    pend.set(reqId, { resolve, op, timer });
    c.publish(BASE + "/request", body, 1).then(() => {
      console.log(ts(), ">>", op, "req=" + reqId, Buffer.byteLength(body) + "B");
      console.log("   " + body.slice(0, 900));
    });
  });
}

function summarize(topic, payload) {
  const kind = topic.split("/").pop();
  let j = null;
  try { j = JSON.parse(payload); } catch (e) { console.log(ts(), "<<", kind, payload.slice(0, 400)); return null; }
  console.log(ts(), "<<", kind, "op=" + (j.operation || "-"), "req=" + (j.requestId || "-"),
    "status=" + (j.status || "-"), "code=" + (j.code || "-"));
  const p = j.payload || {};
  const keep = {};
  for (const k of ["reportedRevision", "declaredRevision", "actualRevision", "appliedVersion",
    "desiredVersion", "desiredGeneration", "locallyModified", "generation", "platformSn",
    "revision", "items", "nodes", "lastTelemetryAt", "lastHistoryAt", "historyState",
    "takeover", "targetVersion", "baseRevision"]) {
    if (j[k] !== undefined) keep[k] = j[k];
    if (p[k] !== undefined) keep["payload." + k] = p[k];
  }
  console.log("   " + JSON.stringify(keep).slice(0, 1200));
  if (j.operation === "config.apply" || (p.configSnapshot || p.targetVersion !== undefined)) {
    console.log("   [command 全文 " + payload.length + "B]");
    console.log("   " + payload.slice(0, 1500));
  }
  return j;
}

const c = new MqttWs();
c.onClose = (code, reason) => console.log(ts(), "连接关闭", code, reason || "");
c.onPub = (topic, payload) => {
  const j = summarize(topic, payload);
  if (!j) return;
  if (pend.has(j.requestId)) {
    const e = pend.get(j.requestId);
    clearTimeout(e.timer);
    pend.delete(j.requestId);
    e.resolve(j);
  } else if (j.operation === "config.apply" && DO_ACK) {
    // 文档第 7 步: 回执走 .../result, appliedVersion=targetVersion,
    // actualRevision=baseRevision, generation 原样带回
    const p = j.payload || {};
    const frame = {
      protocolVersion: 1,
      requestId: j.requestId,
      bindingId: cred.bindingId,
      credentialVersion: cred.credentialVersion,
      operation: "config.apply",
      status: "applied",
      code: "OK",
      appliedVersion: Number(p.targetVersion || 0),
      actualRevision: Number(p.baseRevision || 0),
      payload: { outcome: "applied", failureDetail: "", generation: Number(p.generation || j.generation || 0) },
    };
    if (p.generation !== undefined || j.generation !== undefined) {
      frame.generation = Number(p.generation !== undefined ? p.generation : j.generation);
    }
    const body = JSON.stringify(frame);
    console.log(ts(), ">> result(应答 config.apply) " + Buffer.byteLength(body) + "B");
    console.log("   " + body);
    c.publish(BASE + "/result", body, 1);
  }
};

(async () => {
  console.log("binding=" + cred.bindingId + " credVer=" + cred.credentialVersion + " clientId=" + cred.clientId);
  await c.connect({ url: cred.url, clientId: cred.clientId, username: cred.username, password: cred.secret, clean: false, keepalive: 600 });
  console.log(ts(), "CONNACK ok");
  await c.subscribe(BASE + "/response", 1);
  await c.subscribe(BASE + "/command", 1);
  console.log(ts(), "已订阅 response + command");

  if (DO_REPORT) {
    // ⚠️ 文档要求的【请求】字段。之前固件发的是 reportedRevision/desiredVersion/
    //   desiredFingerprint/desiredGeneration/locallyModified(那是平台的应答形状)。
    const r = await rpc("config.report", {
      preconfigurationSupported: true,
      actualRevision: REV,
      appliedVersion: APPLIED,
      resources: [],
      generation: GEN,
    });
    console.log(ts(), "config.report =>", r.timeout ? "超时(平台没回)" : (r.status + "/" + r.code));
  }

  if (DO_REGISTER) {
    const props = [];
    for (let i = 0; i < 60; i++) {
      if (arg("regshape", "doc") === "device") {
        // 设备当前固件(v21)的真实形状: 属性级 dataType = Modbus 类型
        props.push({
          id: "A" + (i + 1), name: "A" + (i + 1), dataType: MBTYPE,
          modbus: { slave: 1, address: i + ADDRBASE, quantity: 1, functionCode: 3, dataType: MBTYPE },
        });
        continue;
      }
      props.push({
        id: "A" + (i + 1), name: "A" + (i + 1), dataType: TSLTYPE, valueType: "integer",
        unit: "", decimals: 0, source: "manual", isReadonly: true,
        modbus: { slave: 1, address: i + ADDRBASE, functionCode: 3, quantity: 1, dataType: MBTYPE,
          byteOrder: "AB", signed: false, scale: 1, offset: 0 },
      });
    }
    const r = await rpc("node.register", {
      nodes: [{
        nodeKey: NODE, deviceName: NODE,
        endpoint: { commName: "rtu1", slaveAddr: "1" },
        source: arg("src", "manual"), owner: arg("owner", "local"), acquisition: "active",
        capabilities: ["telemetry", "write"],
        revision: arg("revstr", "0".repeat(64)),
        model: { tslName: NODE, modelKey: NODE, revision: "0".repeat(64), properties: props },
      }],
    });
    console.log(ts(), "node.register =>", r.timeout ? "超时" : (r.status + "/" + r.code));
  }

  if (DO_TELEMETRY) {
    const nItems = Number(arg("items", "1"));
    const items = [];
    for (let i = 0; i < nItems; i++) {
      items.push({ id: "A" + (i + 1), value: Number(arg("value", "12.5")) + i, sampledAt: Date.now(), quality: "good" });
    }
    const body = JSON.stringify({
      protocolVersion: 1,
      bindingId: cred.bindingId,
      messageId: nid("msg"),
      nodeKey: NODE,
      items: items,
    });
    await c.publish(BASE + "/telemetry/" + NODE, body, 1);
    console.log(ts(), ">> telemetry " + NODE + " items=" + nItems + " " + Buffer.byteLength(body) + "B");
  }

  if (DO_RECEIPT) {
    const r = await rpc("receipt.query", {});
    console.log(ts(), "receipt.query =>", r.timeout ? "超时" : (r.status + "/" + r.code));
  }

  if (DO_LISTEN || LISTEN > 0) {
    const sec = LISTEN > 0 ? LISTEN : 30;
    console.log(ts(), "监听 command " + sec + "s ...");
    await new Promise((r) => setTimeout(r, sec * 1000));
  }

  c.close();
  setTimeout(() => process.exit(0), 300);
})().catch((e) => { console.log("FAIL:", e.message); process.exit(1); });
