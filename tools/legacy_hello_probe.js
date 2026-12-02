#!/usr/bin/env node
// 老协议探针：用新凭证连上，往老的 hello topic 发一帧 platform，看平台有没有反应。
//
//   node tools/legacy_hello_probe.js --minutes 2
//
// 会订阅老协议的 5 条下行 topic（精确 topic，不用通配 —— 通配会被 broker 踢）。

const fs = require("fs");
const path = require("path");
const { MqttWs } = require("./lib/mqttws");

const argv = process.argv.slice(2);
function arg(n, d) { const i = argv.indexOf(n); return i >= 0 && argv[i + 1] ? argv[i + 1] : d; }
const FILE = arg("--file", path.join(__dirname, "..", ".local", "pair_VL20061117001.json"));
const MINUTES = Number(arg("--minutes", "2"));
const IMEI = arg("--imei", "869080075456600");

const cred = JSON.parse(fs.readFileSync(FILE, "utf8"));
const sn = cred.sn;
const base = "$vkbox/v1/b/" + cred.bindingId + "/c/" + cred.credentialVersion;
const ts = () => new Date().toISOString().slice(11, 23);

const legacySubs = [
  "/sys/thing/gw/config/get/" + sn,
  "/sys/thing/gw/service/invoke/" + sn,
  "/sys/thing/gw/service/invoke/" + sn + "-1",
  "/sys/thing/gw/property/set/" + sn,
  "/sys/thing/gw/property/get/" + sn,
];

(async () => {
  const c = new MqttWs();
  let closed = false;
  c.onClose = (code, reason) => { closed = true; console.log(ts(), "!! 连接被关闭", code, reason || ""); };
  c.onPub = (topic, payload) => {
    console.log(ts(), "<<", topic, payload.length + "B");
    console.log(payload);
  };

  await c.connect({ url: cred.url, clientId: cred.clientId, username: cred.username, password: cred.secret, clean: false, keepalive: 1200 });
  console.log(ts(), "CONNACK ok（新凭证 gwc_" + sn + "_v1）");

  // 新协议的 command 也留着
  try { await c.subscribe(base + "/command", 1); } catch (e) { }
  try { await c.subscribe(base + "/response", 1); } catch (e) { }

  console.log(ts(), "-- 逐条订阅老协议下行 topic --");
  if (argv.includes("--nosub")) {
    console.log(ts(), "  (--nosub: 跳过老 topic 订阅，只测 publish)");
  } else {
    for (const t of legacySubs) {
      if (closed) break;
      try {
        const rc = await c.subscribe(t, 1);
        console.log(ts(), "  " + t + " → rc=" + rc + (rc === 0x80 ? " (被拒)" : ""));
      } catch (e) {
        console.log(ts(), "  " + t + " → 失败: " + e.message);
      }
    }
    if (closed) { console.log(ts(), "订阅过程中被踢，退出"); process.exit(2); }
  }

  const hello = JSON.stringify({
    vendor: "VKBoxLite",
    model: "VKBox-Lite",
    fwVersion: "1.0.2",
    deviceId: IMEI,
    topicFormat: "v3",
    onboardingMode: "platform",
  });
  const helloTopic = "/sys/thing/gw/config/hello/" + sn;
  console.log(ts(), ">> PUBLISH " + helloTopic);
  console.log("   " + hello);
  await c.publish(helloTopic, hello, 1);

  console.log(ts(), "已发 hello，等 " + MINUTES + " 分钟看有没有回包…");
  const ping = setInterval(() => { try { c.ws.send(Buffer.from([0xC0, 0x00])); } catch (e) { } }, 30000);
  setTimeout(() => {
    clearInterval(ping);
    console.log(ts(), "到时退出（没收到任何下行）");
    c.close();
    setTimeout(() => process.exit(0), 300);
  }, MINUTES * 60000);
})().catch((e) => { console.log("FAIL:", e.message); process.exit(1); });
