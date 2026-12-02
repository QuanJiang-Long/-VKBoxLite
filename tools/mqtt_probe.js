#!/usr/bin/env node
// MQTT over WebSocket 探针：用平台签发的票据，从电脑直连 `wss://.../mqtt`，
// 验证"WSS 通道 + 票据账号 + topic 权限"能不能走通。
//
//   node tools/mqtt_probe.js                      # 只 CONNECT + SUBSCRIBE，不配对
//   node tools/mqtt_probe.js --prepare            # 再发一帧 prepare（会在平台建候选绑定）
//   node tools/mqtt_probe.js --sn VL20061117001
//
// 依赖：Node 22+ 自带的全局 WebSocket（无第三方包）。
// 不经过 Air780EP、不经过 4G。

const https = require("https");

const argv = process.argv.slice(2);
function arg(name, def) { const i = argv.indexOf(name); return i >= 0 && argv[i + 1] ? argv[i + 1] : def; }
const SN = arg("--sn", "VL20061117001");
const DO_PREPARE = argv.includes("--prepare");
const HOST = arg("--host", "dz.voltkun.com");
const TIMEOUT_MS = Number(arg("--timeout", "15000"));

// ---------------- claim ----------------
function claim(sn) {
  return new Promise((resolve, reject) => {
    const body = JSON.stringify({ sn });
    const req = https.request({
      host: HOST, path: "/prod-api/iot/gateway/activation/claim", method: "POST",
      headers: { "Content-Type": "application/json", "Content-Length": Buffer.byteLength(body) },
      timeout: TIMEOUT_MS,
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

// ---------------- MQTT 编码 ----------------
function varint(n) { const o = []; do { let d = n % 128; n = Math.floor(n / 128); if (n > 0) d |= 0x80; o.push(d); } while (n > 0); return Buffer.from(o); }
function u16(n) { return Buffer.from([(n >> 8) & 0xff, n & 0xff]); }
function str(s) { const b = Buffer.from(s, "utf8"); return Buffer.concat([u16(b.length), b]); }
function pkt(type, flags, body) { return Buffer.concat([Buffer.from([(type << 4) | flags]), varint(body.length), body]); }

function connectPkt(clientId, user, pass) {
  const vh = Buffer.concat([str("MQTT"), Buffer.from([4, 0xC2]), u16(60)]); // user+pass+clean
  return pkt(1, 0, Buffer.concat([vh, str(clientId), str(user), str(pass)]));
}
function subscribePkt(id, topic, qos) { return pkt(8, 2, Buffer.concat([u16(id), str(topic), Buffer.from([qos || 1])])); }
function publishPkt(id, topic, payload, qos) {
  const vh = Buffer.concat([str(topic), u16(id)]);
  return pkt(3, qos === 0 ? 0 : 2, Buffer.concat([vh, Buffer.from(payload, "utf8")]));
}

// ---------------- MQTT 解包 ----------------
function parsePackets(buf) {
  const out = [];
  let i = 0;
  while (i < buf.length) {
    const h = buf[i];
    let mul = 1, len = 0, j = i + 1, b;
    do { b = buf[j++]; len += (b & 0x7f) * mul; mul *= 128; } while (b & 0x80 && j < buf.length);
    const body = buf.slice(j, j + len);
    if (body.length < len) break;
    out.push({ type: (h >> 4) & 0x0f, flags: h & 0x0f, body });
    i = j + len;
  }
  return out;
}
function readStr(b, off) { const n = (b[off] << 8) | b[off + 1]; return { s: b.slice(off + 2, off + 2 + n).toString("utf8"), off: off + 2 + n }; }

function describe(p) {
  switch (p.type) {
    case 2: return "CONNACK sessionPresent=" + (p.body[0] & 1) + " rc=" + p.body[1];
    case 9: return "SUBACK id=" + ((p.body[0] << 8) | p.body[1]) + " rc=" + p.body[2];
    case 3: { const t = readStr(p.body, 0); return "PUBLISH topic=" + t.s + " payload=" + p.body.slice(t.off).toString("utf8"); }
    case 13: return "PINGRESP";
    default: return "type=" + p.type + " body=" + p.body.toString("hex").slice(0, 120);
  }
}

// ---------------- 主流程 ----------------
function sleep(ms) { return new Promise((r) => setTimeout(r, ms)); }

(async () => {
  console.log("SN =", SN, " prepare =", DO_PREPARE);
  const t = await claim(SN);
  const now = Math.floor(Date.now() / 1000);
  console.log("ticket: id=" + t.ticketId + " sn=" + t.expectedSn + " broker=" + t.brokerUrl + " expiresIn=" + (t.expiresAt - now) + "s");
  if (t.expectedSn !== SN) { console.log("!! expectedSn 不匹配，停止"); process.exit(1); }

  const exchangeId = "ex-" + Date.now().toString(36) + "-" + Math.random().toString(36).slice(2, 8);
  const clientId = "vkpair-" + t.ticketId + "-" + exchangeId;
  const user = "tkt_" + t.ticketId;
  const replyTopic = "$vkbox/v1/pair/" + t.ticketId + "/" + exchangeId + "/reply";
  const reqTopic = "$vkbox/v1/pair/" + t.ticketId + "/" + exchangeId + "/request";
  console.log("clientId =", clientId);

  const url = t.brokerUrl + (t.brokerUrl.endsWith("/mqtt") ? "" : "/mqtt");
  const ws = new WebSocket(url, "mqtt");
  ws.binaryType = "arraybuffer";

  const replies = [];
  let waiters = [];
  function onPacket(p) {
    console.log("  <<", describe(p));
    if (p.type === 3) {
      const tp = readStr(p.body, 0);
      const payload = p.body.slice(tp.off).toString("utf8");
      replies.push(payload);
      waiters.forEach((w) => w());
    }
  }
  function waitReply(ms) {
    return new Promise((resolve) => {
      if (replies.length) return resolve(replies[replies.length - 1]);
      const to = setTimeout(() => resolve(null), ms);
      waiters.push(() => { clearTimeout(to); resolve(replies[replies.length - 1]); });
    });
  }

  ws.onmessage = (ev) => {
    const buf = Buffer.from(ev.data);
    parsePackets(buf).forEach(onPacket);
  };
  ws.onerror = (e) => console.log("WS error:", e.message || e.type);
  ws.onclose = (ev) => console.log("WS closed:", ev.code, ev.reason);

  await new Promise((resolve, reject) => {
    const to = setTimeout(() => reject(new Error("WS 连接超时")), TIMEOUT_MS);
    ws.onopen = () => { clearTimeout(to); resolve(); };
    ws.onclose = (ev) => { clearTimeout(to); reject(new Error("WS 被关闭 code=" + ev.code)); };
  });
  console.log("WS open ✓  (subprotocol =", ws.protocol || "-", ")");

  ws.send(connectPkt(clientId, user, t.ticketSecret));
  await sleep(1200);
  ws.send(subscribePkt(1, replyTopic, 1));
  await sleep(800);

  if (DO_PREPARE) {
    const body = JSON.stringify({
      protocolVersion: 1,
      requestId: "rq-prepare-" + Date.now().toString(36),
      bindingId: "",
      credentialVersion: 0,
      operation: "prepare",
      issuedAt: now,
      expiresAt: now + 300,
      payload: { expectedSn: SN },
    });
    console.log("  >> PUBLISH", reqTopic);
    ws.send(publishPkt(2, reqTopic, body, 1));
    const r = await waitReply(10000);
    console.log(r ? "REPLY:\n" + r : "!! 10s 内没有 reply");
  } else {
    console.log("  (未发 prepare；加 --prepare 才会真的配对)");
  }

  ws.close();
  await sleep(300);
  process.exit(0);
})().catch((e) => { console.log("FAIL:", e.message); process.exit(1); });
