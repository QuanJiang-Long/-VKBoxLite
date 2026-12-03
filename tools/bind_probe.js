// tools/bind_probe.js —— 把 .local/pair_<SN>.json 里的平台绑定凭据写进设备
//
// 设备侧命令(W:BIND / W:MODE)已经在 firmware 里实现；这个脚本只是替你把
// 串口那一步跑完，省得手动拼一条 400 多字节的 JSON。
//
// 用法(设备插 USB，关掉前端/其它占用 VUART 的程序):
//   node tools/bind_probe.js --port COM12
//   node tools/bind_probe.js --port COM12 --sn VL20061117001 --node nk-1
//
// 注意: 不写 W:BOOTMODE —— 它会把另一档的配置清掉(platform 会清 ds_poll，
//   也就是手动档的点表)。要改开机默认模式请在前端里显式选择。
//
// 只读 .local/pair_*.json，不改它；secret 只在本进程内存里过一遍。

const fs = require("fs");
const path = require("path");

function arg(name, def) {
  const i = process.argv.indexOf("--" + name);
  return i >= 0 && i + 1 < process.argv.length ? process.argv[i + 1] : def;
}

let SerialPort;
try {
  ({ SerialPort } = require(path.join(__dirname, "..", "frontend", "node_modules", "serialport")));
} catch (e) {
  console.error("[bind] 找不到 serialport，先在 frontend 下 npm install");
  process.exit(2);
}

const portPath = arg("port");
const sn = arg("sn", "VL20061117001");
const nodeKey = arg("node", "nk-1");
const baud = Number(arg("baud", "115200"));
if (!portPath) {
  console.error("用法: node tools/bind_probe.js --port COM12 [--sn VL...] [--node nk-1]");
  process.exit(2);
}

const credFile = path.join(__dirname, "..", ".local", "pair_" + sn + ".json");
if (!fs.existsSync(credFile)) {
  console.error("[bind] 找不到 " + credFile + "，先跑 tools/pair_probe.js");
  process.exit(2);
}
const cred = JSON.parse(fs.readFileSync(credFile, "utf8"));

// url 可能是 wss://host/mqtt；平台实测走 1883 明文
function hostOf(u) {
  const m = String(u || "").match(/^[a-z]+:\/\/([^/:]+)/i);
  return m ? m[1] : String(u || "");
}

const binding = {
  host: hostOf(cred.url),
  port: 1883,
  ssl: false,
  clientId: cred.clientId,
  username: cred.username,
  password: cred.secret,
  bindingId: cred.bindingId,
  nodeKey: nodeKey,
  credVer: cred.credentialVersion || 1,
  nodeSn: sn + "-1",
  slave: 1,
};

const port = new SerialPort({ path: portPath, baudRate: baud, autoOpen: false });
let buf = "", printPos = 0;

function waitFor(re, ms) {
  return new Promise((resolve, reject) => {
    const t0 = Date.now();
    const timer = setInterval(() => {
      const m = buf.match(re);
      if (m) {
        clearInterval(timer);
        buf = buf.slice(m.index + m[0].length);
        printPos = 0;
        resolve(m[0]);
      } else if (Date.now() - t0 > ms) {
        clearInterval(timer);
        reject(new Error("等待 " + re + " 超时，收到: " + JSON.stringify(buf.slice(-200))));
      }
    }, 50);
  });
}
function send(line) {
  console.log(">> " + (line.length > 120 ? line.slice(0, 117) + "..." : line));
  port.write(line + "\n");
}

port.on("data", (d) => {
  buf += d.toString("utf8");
  let i;
  while ((i = buf.indexOf("\n", printPos)) >= 0) {
    const line = buf.slice(printPos, i).replace(/\r$/, "");
    printPos = i + 1;
    if (line) console.log("<< " + line);
  }
});
port.on("error", (e) => {
  console.error("[bind] 串口错误:", e.message);
  process.exit(1);
});

(async () => {
  await new Promise((res, rej) => port.open((e) => (e ? rej(e) : res())));
  console.log("[bind] " + portPath + " @" + baud + " 已打开，写入 " + credFile);

  send("R:INFO");
  await waitFor(/RET:INFO=/, 3000).catch(() => {});

  send("W:BIND=" + JSON.stringify(binding));
  const ok = await waitFor(/RET:(BIND=OK|FAIL:BIND:[^\r\n]*)/, 8000);
  if (/FAIL/.test(ok)) throw new Error(ok);

  send("W:MODE=platform");
  const mode = await waitFor(/RET:(MODE=[^\r\n]*|FAIL:MODE:[^\r\n]*)/, 10000);
  if (/FAIL/.test(mode)) throw new Error(mode);

  send("R:BIND");
  await waitFor(/RET:BIND=/, 3000).catch(() => {});

  console.log("[bind] 完成。设备应开始连 " + binding.host + ":" + binding.port);
  port.close(() => process.exit(0));
})().catch((e) => {
  console.error("[bind] 失败:", e.message);
  try { port.close(() => process.exit(1)); } catch (_) { process.exit(1); }
});
