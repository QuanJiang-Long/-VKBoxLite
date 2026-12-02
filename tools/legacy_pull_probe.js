#!/usr/bin/env node
// 老协议「platform 档拉配置」仿真探针：发 hello → 等平台把 ConfigSnapshot 推回来。
//
//   # 1) 只验凭证能不能连（3 秒出结果）
//   node tools/legacy_pull_probe.js --url mqtt://dz.voltkun.com:1883 --user VL20061117001 --pass xxx --connect-only
//
//   # 2) 完整仿真：订老下行 topic + 发 hello + 挂着收配置
//   node tools/legacy_pull_probe.js --url mqtt://dz.voltkun.com:1883 --user VL20061117001 --pass xxx --minutes 3
//
//   # 3) 用新配对凭证连 wss，看老 topic 到底让不让用
//   node tools/legacy_pull_probe.js --cred .local/pair_VL20061117001.json --minutes 1
//
// 支持 --url mqtt://host:port | ws://host/path | wss://host/path
// 不发通配 topic（broker 会踢）。

const fs = require("fs");
const net = require("net");
const path = require("path");

const argv = process.argv.slice(2);
function arg(n, d) { const i = argv.indexOf(n); return i >= 0 && argv[i + 1] ? argv[i + 1] : d; }
const has = (n) => argv.includes(n);

const SN = arg("--sn", "VL20061117001");
const IMEI = arg("--imei", "869080075456600");
const MODE = arg("--mode", "platform");
const MINUTES = Number(arg("--minutes", "3"));
const CONNECT_ONLY = has("--connect-only");
const NO_SUB = has("--nosub");
const NO_HELLO = has("--nohello");

let url = arg("--url", "");
let user = arg("--user", "");
let pass = arg("--pass", "");
let clientId = arg("--client", "vkbox-legacy-" + SN + "-" + Math.random().toString(36).slice(2, 8));

const credFile = arg("--cred", "");
if (credFile) {
  const c = JSON.parse(fs.readFileSync(path.resolve(credFile), "utf8"));
  url = url || c.url;
  user = user || c.username;
  pass = pass || c.secret;
  clientId = arg("--client", c.clientId);
}
if (!url) url = "mqtt://dz.voltkun.com:1883";

const ts = () => new Date().toISOString().slice(11, 23);
const log = (...a) => console.log(ts(), ...a);

// ---------------- MQTT 编码 ----------------
function varint(n) { const o = []; do { let d = n % 128; n = Math.floor(n / 128); if (n > 0) d |= 0x80; o.push(d); } while (n > 0); return Buffer.from(o); }
function u16(n) { return Buffer.from([(n >> 8) & 0xff, n & 0xff]); }
function str(s) { const b = Buffer.from(String(s), "utf8"); return Buffer.concat([u16(b.length), b]); }
function pkt(type, flags, body) { return Buffer.concat([Buffer.from([(type << 4) | flags]), varint(body.length), body]); }
function connectPkt() {
  const flags = 0x02 | (user ? 0x80 : 0) | (pass ? 0x40 : 0); // clean session
  const vh = Buffer.concat([str("MQTT"), Buffer.from([4, flags]), u16(60)]);
  const parts = [vh, str(clientId)];
  if (user) parts.push(str(user));
  if (pass) parts.push(str(pass));
  return pkt(1, 0, Buffer.concat(parts));
}
function subscribePkt(id, topic) { return pkt(8, 2, Buffer.concat([u16(id), str(topic), Buffer.from([1])])); }
function publishPkt(id, topic, payload) { return pkt(3, 2, Buffer.concat([str(topic), u16(id), Buffer.from(payload, "utf8")])); }
function pingPkt() { return Buffer.from([0xc0, 0x00]); }

// ---------------- MQTT 解包（增量） ----------------
function makeParser(onPkt) {
  let buf = Buffer.alloc(0);
  return (chunk) => {
    buf = Buffer.concat([buf, chunk]);
    for (;;) {
      if (buf.length < 2) return;
      const h = buf[0];
      let mul = 1, len = 0, i = 1, b;
      do {
        if (i >= buf.length) return;
        b = buf[i++];
        len += (b & 0x7f) * mul; mul *= 128;
        if (mul > 128 * 128 * 128) { log("!! 非法剩余长度"); return; }
      } while (b & 0x80);
      if (buf.length < i + len) return;
      const body = buf.slice(i, i + len);
      buf = buf.slice(i + len);
      onPkt({ type: (h >> 4) & 0x0f, flags: h & 0x0f, body });
    }
  };
}
function readStr(b, off) { const n = (b[off] << 8) | b[off + 1]; return { s: b.slice(off + 2, off + 2 + n).toString("utf8"), off: off + 2 + n }; }

// ---------------- 连接 ----------------
function connectTcp(host, port) {
  return new Promise((resolve, reject) => {
    const s = net.connect({ host, port });
    s.setNoDelay(true);
    s.once("connect", () => resolve(s));
    s.once("error", reject);
    setTimeout(() => reject(new Error("TCP 连接超时")), 8000);
  });
}
function connectWs(u) {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(u, "mqtt");
    ws.binaryType = "arraybuffer";
    ws.onopen = () => resolve(ws);
    ws.onerror = () => reject(new Error("WS 连接失败"));
    setTimeout(() => reject(new Error("WS 连接超时")), 8000);
  });
}

function parseUrl(u) {
  if (u.startsWith("mqtt://")) { const p = new URL(u); return { kind: "tcp", host: p.hostname, port: Number(p.port || 1883) }; }
  if (u.startsWith("ws://") || u.startsWith("wss://")) return { kind: "ws", url: u };
  const m = u.match(/^([^:]+):(\d+)$/);
  if (m) return { kind: "tcp", host: m[1], port: Number(m[2]) };
  throw new Error("看不懂 --url: " + u);
}

const legacySubs = [
  "/sys/thing/gw/config/get/" + SN,
  "/sys/thing/gw/service/invoke/" + SN,
  "/sys/thing/gw/property/set/" + SN,
  "/sys/thing/gw/property/get/" + SN,
];

(async () => {
  const t = parseUrl(url);
  log("目标:", url, " user=" + (user || "-"), " clientId=" + clientId);

  let transport, send, closeTransport;
  if (t.kind === "tcp") {
    const s = await connectTcp(t.host, t.port);
    transport = s;
    send = (b) => s.write(b);
    closeTransport = () => s.destroy();
  } else {
    const ws = await connectWs(t.url);
    transport = ws;
    send = (b) => ws.send(b);
    closeTransport = () => ws.close();
  }
  log("传输层已连上 (" + t.kind + ")");

  let connack = null;
  let closed = false;
  const waiters = new Map();
  const onPkt = (p) => {
    if (p.type === 2) {
      connack = { sessionPresent: p.body[0] & 1, rc: p.body[1] };
      log("CONNACK sessionPresent=" + connack.sessionPresent + " rc=" + connack.rc +
        ({ 0: " (通过)", 1: " (协议版本被拒)", 2: " (clientId 被拒)", 4: " (用户名/密码错)", 5: " (未授权)" }[connack.rc] || ""));
    } else if (p.type === 9) {
      const id = (p.body[0] << 8) | p.body[1];
      const rc = p.body[2];
      log("SUBACK id=" + id + " rc=" + rc + (rc === 0x80 ? " (被拒)" : ""));
      const w = waiters.get(id); if (w) { waiters.delete(id); w(rc); }
    } else if (p.type === 3) {
      const tp = readStr(p.body, 0);
      const qos = (p.flags >> 1) & 3;
      const payload = p.body.slice(tp.off + (qos ? 2 : 0)).toString("utf8");
      log("<< PUBLISH", tp.s, "(" + Buffer.byteLength(payload) + "B)");
      console.log("   " + payload);
    } else if (p.type === 13) {
      log("PINGRESP");
    } else {
      log("<< type=" + p.type + " " + p.body.toString("hex").slice(0, 120));
    }
  };
  const parser = makeParser(onPkt);

  if (t.kind === "tcp") transport.on("data", parser);
  else transport.onmessage = (ev) => parser(Buffer.from(ev.data));

  const onClosed = (why) => { if (!closed) { closed = true; log("!! 连接关闭", why || ""); } };
  if (t.kind === "tcp") {
    transport.on("close", () => onClosed("tcp close"));
    transport.on("error", (e) => onClosed("tcp error: " + e.message));
  } else {
    transport.onclose = (ev) => onClosed("code=" + ev.code + " " + (ev.reason || ""));
    transport.onerror = () => onClosed("ws error");
  }

  send(connectPkt());
  const deadline = Date.now() + 6000;
  while (!connack && !closed && Date.now() < deadline) await new Promise((r) => setTimeout(r, 50));
  if (!connack) { log("!! 没等到 CONNACK"); closeTransport(); process.exit(2); }
  if (connack.rc !== 0) { log("凭证被拒，退出"); closeTransport(); process.exit(1); }
  if (CONNECT_ONLY) { log("--connect-only: 通过"); closeTransport(); setTimeout(() => process.exit(0), 200); return; }

  const subOne = (id, topic) => new Promise((resolve) => {
    waiters.set(id, resolve);
    send(subscribePkt(id, topic));
    setTimeout(() => { if (waiters.has(id)) { waiters.delete(id); resolve(-1); } }, 4000);
  });

  if (!NO_SUB) {
    log("-- 订阅老协议下行 topic（逐条，精确） --");
    let id = 10;
    for (const topic of legacySubs) {
      if (closed) break;
      const rc = await subOne(id++, topic);
      log("  " + topic + " → " + (rc === -1 ? "超时" : "rc=" + rc));
      if (closed) break;
    }
    if (closed) { log("订阅阶段被踢 → 这个凭证没有老 topic 权限"); process.exit(2); }
  }

  if (!NO_HELLO) {
    const hello = JSON.stringify({
      vendor: "VKBoxLite",
      model: "VKBox-Lite",
      fwVersion: "1.0.2",
      deviceId: IMEI,
      topicFormat: "v3",
      onboardingMode: MODE,
    });
    const topic = "/sys/thing/gw/config/hello/" + SN;
    log(">> PUBLISH", topic);
    console.log("   " + hello);
    send(publishPkt(5, topic, hello));
    await new Promise((r) => setTimeout(r, 500));
    if (closed) { log("发 hello 后被踢 → 这个凭证没有老 topic 权限"); process.exit(2); }
  }

  log("挂 " + MINUTES + " 分钟等平台推 ConfigSnapshot…");
  const ping = setInterval(() => { if (!closed) { try { send(pingPkt()); } catch (e) { } } }, 20000);
  setTimeout(() => {
    clearInterval(ping);
    log("到时退出（" + (closed ? "连接已断" : "连接还在，没收到配置") + "）");
    try { closeTransport(); } catch (e) { }
    setTimeout(() => process.exit(0), 300);
  }, MINUTES * 60000);
})().catch((e) => { console.log("FAIL:", e.message); process.exit(1); });
