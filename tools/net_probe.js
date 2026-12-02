#!/usr/bin/env node
// 平台连通性探针：判断"是平台没开"还是"本机网络封端口"。
//
//   node tools/net_probe.js
//   node tools/net_probe.js --host dz.voltkun.com
//   node tools/net_probe.js --claim VL20061117001     # 顺带测 claim（会真的向平台领票）
//
// 只读诊断：除 --claim 外不会向平台写任何东西。
// 换网络（手机热点）后再跑一遍，两次结果不同 = 本机网络问题。

const tls = require("tls");
const net = require("net");
const https = require("https");

const argv = process.argv.slice(2);
function arg(name, def) {
  const i = argv.indexOf(name);
  return i >= 0 && argv[i + 1] ? argv[i + 1] : def;
}
const HOST = arg("--host", "dz.voltkun.com");
const CLAIM_SN = arg("--claim", null);
const TIMEOUT_MS = Number(arg("--timeout", "12000"));

function line(s) { console.log(s); }

// ---------- 本机出口 IP（区分"哪个网络"） ----------
function egressIp() {
  return new Promise((resolve) => {
    const req = https.get({ host: "api.ipify.org", path: "/", timeout: 8000 }, (res) => {
      let b = "";
      res.on("data", (d) => (b += d));
      res.on("end", () => resolve(b.trim() || "?"));
    });
    req.on("timeout", () => { req.destroy(); resolve("timeout"); });
    req.on("error", () => resolve("?"));
  });
}

// ---------- 1) TLS 握手（8883 / 443） ----------
function tlsProbe(port, maxVersion) {
  return new Promise((resolve) => {
    const t0 = Date.now();
    let done = false;
    const opts = {
      host: HOST, port, servername: HOST, rejectUnauthorized: false,
      timeout: TIMEOUT_MS,
    };
    if (maxVersion) opts.maxVersion = maxVersion;
    const s = tls.connect(opts, () => {
      if (done) return;
      done = true;
      const c = s.getPeerCertificate();
      resolve({
        ok: true, ms: Date.now() - t0, proto: s.getProtocol(),
        subject: c && c.subject && c.subject.CN,
        issuer: c && c.issuer && c.issuer.CN,
        validTo: c && c.valid_to,
      });
      s.destroy();
    });
    s.on("timeout", () => { if (!done) { done = true; resolve({ ok: false, ms: Date.now() - t0, why: "timeout" }); } s.destroy(); });
    s.on("error", (e) => { if (!done) { done = true; resolve({ ok: false, ms: Date.now() - t0, why: e.code || e.message }); } });
  });
}

// ---------- 2) WSS 升级（443） ----------
function wssProbe() {
  return new Promise((resolve) => {
    const t0 = Date.now();
    let done = false;
    const s = tls.connect({ host: HOST, port: 443, servername: HOST, rejectUnauthorized: false, timeout: TIMEOUT_MS }, () => {
      const key = Buffer.from("0123456789abcdef0123456789abcdef").toString("base64");
      s.write(
        "GET /mqtt HTTP/1.1\r\n" +
        "Host: " + HOST + "\r\n" +
        "Upgrade: websocket\r\nConnection: Upgrade\r\n" +
        "Sec-WebSocket-Key: " + key + "\r\n" +
        "Sec-WebSocket-Version: 13\r\n" +
        "Sec-WebSocket-Protocol: mqtt\r\n\r\n"
      );
    });
    s.once("data", (d) => {
      if (done) return;
      done = true;
      const head = d.toString("latin1").split("\r\n").slice(0, 6);
      resolve({ ok: /^HTTP\/1\.1 101/.test(head[0] || ""), ms: Date.now() - t0, head });
      s.destroy();
    });
    s.on("timeout", () => { if (!done) { done = true; resolve({ ok: false, ms: Date.now() - t0, why: "timeout" }); } s.destroy(); });
    s.on("error", (e) => { if (!done) { done = true; resolve({ ok: false, ms: Date.now() - t0, why: e.code || e.message }); } });
  });
}

// ---------- 3) 明文 1883：发 MQTT CONNECT 看 CONNACK ----------
function mqtt1883Probe() {
  return new Promise((resolve) => {
    const t0 = Date.now();
    let done = false;
    const c = net.connect({ host: HOST, port: 1883 }, () => {
      const p = Buffer.from([0x00, 0x04, 0x4d, 0x51, 0x54, 0x54, 0x04, 0x02, 0x00, 0x3c, 0x00, 0x04, 0x64, 0x69, 0x61, 0x67]);
      c.write(Buffer.concat([Buffer.from([0x10, p.length]), p]));
    });
    c.on("data", (d) => {
      if (done) return;
      done = true;
      // CONNACK: 20 02 <flags> <rc>
      const rc = d.length >= 4 ? d[3] : -1;
      const why = { 0: "accepted", 1: "bad protocol", 2: "bad clientId", 4: "bad user/pass", 5: "not authorized" }[rc] || ("rc=" + rc);
      resolve({ ok: d[0] === 0x20, ms: Date.now() - t0, rc, why, hex: d.toString("hex") });
      c.destroy();
    });
    c.setTimeout(TIMEOUT_MS, () => { if (!done) { done = true; resolve({ ok: false, ms: Date.now() - t0, why: "timeout" }); } c.destroy(); });
    c.on("error", (e) => { if (!done) { done = true; resolve({ ok: false, ms: Date.now() - t0, why: e.code || e.message }); } });
  });
}

// ---------- 4) claim（会真的领票） ----------
function claimProbe(sn) {
  return new Promise((resolve) => {
    const body = JSON.stringify({ sn });
    const t0 = Date.now();
    const req = https.request({
      host: HOST, path: "/prod-api/iot/gateway/activation/claim", method: "POST",
      headers: { "Content-Type": "application/json", "Content-Length": Buffer.byteLength(body) },
      timeout: TIMEOUT_MS,
    }, (res) => {
      let b = "";
      res.on("data", (d) => (b += d));
      res.on("end", () => {
        let j = null;
        try { j = JSON.parse(b); } catch (e) { /* 非 JSON */ }
        const code = j && j.code;
        const biz = j && (j.bizCode || (j.data && j.data.bizCode));
        const hasTicket = !!(j && j.data && j.data.ticketInfoJson);
        resolve({
          ok: code === 200 && hasTicket, http: res.statusCode, ms: Date.now() - t0,
          code, bizCode: biz, msg: j && j.msg, hasTicket,
          raw: hasTicket ? "(ticket 已返回，内容不打印)" : b.slice(0, 300),
        });
      });
    });
    req.on("timeout", () => { req.destroy(); resolve({ ok: false, why: "timeout" }); });
    req.on("error", (e) => resolve({ ok: false, why: e.code || e.message }));
    req.end(body);
  });
}

function show(label, r) {
  const ok = r.ok ? "OK  " : "FAIL";
  const tail = r.ok
    ? [r.proto, r.ms + "ms", r.subject ? "CN=" + r.subject : "", r.issuer ? "issuer=" + r.issuer : "", r.validTo ? "to=" + r.validTo : "", r.rc !== undefined ? "rc=" + r.rc + "(" + r.why + ")" : "", r.head ? JSON.stringify(r.head.slice(0, 2)) : "", r.code !== undefined ? "http=" + r.http + " code=" + r.code + " biz=" + (r.bizCode || "-") + " msg=" + (r.msg || "-") : ""]
        .filter(Boolean).join("  ")
    : (r.why || r.msg || "") + "  " + (r.ms || "") + "ms";
  line(label.padEnd(26) + ok + "  " + tail);
  if (!r.ok && r.raw) line(" ".repeat(26) + "      " + r.raw);
  if (r.ok && r.code !== undefined) line(" ".repeat(26) + "      " + (r.hasTicket ? "拿到 ticketInfoJson ✓" : r.raw));
}

(async () => {
  const ip = await egressIp();
  line("host = " + HOST + "   出口IP = " + ip + "   timeout = " + TIMEOUT_MS + "ms");
  line("");
  line("-- 传输层 --");
  show("8883 TLS1.3", await tlsProbe(8883, "TLSv1.3"));
  show("8883 TLS1.2", await tlsProbe(8883, "TLSv1.2"));
  show("443  TLS1.3", await tlsProbe(443, "TLSv1.3"));
  show("443  WSS /mqtt", await wssProbe());
  show("1883 明文 MQTT", await mqtt1883Probe());

  if (CLAIM_SN) {
    line("");
    line("-- claim（会向平台领票） --");
    show("claim " + CLAIM_SN, await claimProbe(CLAIM_SN));
  }
  line("");
  line("判读：8883 两个版本都 FAIL、443 OK → 大概率是本机网络封了 8883（换手机热点复测）；");
  line("      两个网络都 FAIL → 平台侧没开 8883。");
})();
