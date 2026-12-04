// tools/acl_probe.js —— 试各种 clientId, 看 ACL 认哪个
// 用法: node tools\acl_probe.js --sn VL20261012001
const fs = require("fs");
const path = require("path");
const { MqttWs } = require("./lib/mqttws");

const argv = process.argv.slice(2);
function arg(n, d) { const i = argv.indexOf("--" + n); return i >= 0 && i + 1 < argv.length ? argv[i + 1] : d; }
const SN = arg("sn", "VL20261012001");
const cred = JSON.parse(fs.readFileSync(path.join(__dirname, "..", ".local", "pair_" + SN + ".json"), "utf8"));

const bid = cred.bindingId;
const cands = [
  cred.clientId,                       // 设备自己的(会把设备顶掉)
  "vkbox-" + bid + "-c1",
  "vkbox-" + bid + "-c2",
  "vkbox-" + bid + "-c4",
  "vkbox-" + bid + "-pc",
  "vkbox-" + bid,
  "vkbox-" + bid + "-c3-pc",
  "pc-" + bid,
  "vkboxpair-" + bid,
];

(async () => {
  for (const cid of cands) {
    const c = new MqttWs();
    let closed = null;
    c.onClose = (code, reason) => { closed = code + " " + (reason || ""); };
    let verdict = "?";
    try {
      await c.connect({ url: cred.url, clientId: cid, username: cred.username, password: cred.secret, clean: false });
      verdict = "CONNACK OK";
      // 顺便试订 result 面
      try {
        const rc = await c.subscribe("$vkbox/v1/b/" + bid + "/c/" + cred.credentialVersion + "/result", 1);
        verdict += "  subscribe(result) rc=" + rc;
      } catch (e) { verdict += "  subscribe fail: " + e.message; }
      await new Promise(r => setTimeout(r, 400));
      c.close();
      await new Promise(r => setTimeout(r, 200));
    } catch (e) {
      verdict = "FAIL: " + (e.message || "").slice(0, 60) + (closed ? (" [" + closed + "]") : "");
    }
    console.log((verdict.indexOf("OK") >= 0 ? "✔ " : "✘ ") + cid.padEnd(48) + " " + verdict);
    await new Promise(r => setTimeout(r, 300));
  }
  process.exit(0);
})();
