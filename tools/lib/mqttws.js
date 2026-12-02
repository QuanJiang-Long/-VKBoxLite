// 最小 MQTT 3.1.1 over WebSocket 客户端（只够探针用）。
// 用 Node 22+ 自带的全局 WebSocket，无第三方依赖。
//
// 用法：
//   const { MqttWs } = require("./lib/mqttws");
//   const c = new MqttWs();
//   await c.connect({url, clientId, username, password, clean:true});
//   c.onPublish((topic, payload) => ...);
//   await c.subscribe("$vkbox/v1/.../reply", 1);
//   await c.publish(topic, jsonString, 1);

function varint(n) {
  const o = [];
  do { let d = n % 128; n = Math.floor(n / 128); if (n > 0) d |= 0x80; o.push(d); } while (n > 0);
  return Buffer.from(o);
}
function u16(n) { return Buffer.from([(n >> 8) & 0xff, n & 0xff]); }
function str(s) { const b = Buffer.from(s, "utf8"); return Buffer.concat([u16(b.length), b]); }
function pkt(type, flags, body) { return Buffer.concat([Buffer.from([(type << 4) | flags]), varint(body.length), body]); }

class MqttWs {
  constructor() {
    this.ws = null;
    this.buf = Buffer.alloc(0);
    this.nextId = 1;
    this.waiters = new Map();   // packetId -> {resolve, reject, kind}
    this.onPub = null;
    this.onClose = null;
    this.closed = false;
  }

  connect({ url, clientId, username, password, clean = true, timeout = 15000, keepalive = 60 }) {
    return new Promise((resolve, reject) => {
      const ws = new WebSocket(url, "mqtt");
      ws.binaryType = "arraybuffer";
      this.ws = ws;
      const to = setTimeout(() => reject(new Error("WS 连接超时")), timeout);

      ws.onopen = () => {
        clearTimeout(to);
        // CONNECT: user + pass + clean
        const flags = 0x80 | 0x40 | (clean ? 0x02 : 0x00);
        const vh = Buffer.concat([str("MQTT"), Buffer.from([4, flags]), u16(keepalive)]);
        ws.send(pkt(1, 0, Buffer.concat([vh, str(clientId), str(username), str(password)])));
      };
      ws.onmessage = (ev) => {
        this.buf = Buffer.concat([this.buf, Buffer.from(ev.data)]);
        this._drain();
      };
      ws.onerror = (e) => { clearTimeout(to); reject(new Error("WS error: " + (e.message || e.type))); };
      ws.onclose = (ev) => {
        this.closed = true;
        if (this.onClose) this.onClose(ev.code, ev.reason);
        for (const [, w] of this.waiters) w.reject(new Error("连接已关闭"));
        this.waiters.clear();
      };

      // CONNACK 由 _drain 分发
      this.waiters.set(0, {
        kind: "connack",
        resolve: (rc) => { clearTimeout(to); rc === 0 ? resolve() : reject(new Error("CONNACK rc=" + rc)); },
        reject: (e) => { clearTimeout(to); reject(e); },
      });
    });
  }

  _drain() {
    while (this.buf.length >= 2) {
      const h = this.buf[0];
      let mul = 1, len = 0, i = 1, b;
      do {
        if (i >= this.buf.length) return;
        b = this.buf[i++];
        len += (b & 0x7f) * mul; mul *= 128;
      } while (b & 0x80);
      if (this.buf.length < i + len) return;
      const body = this.buf.slice(i, i + len);
      this.buf = this.buf.slice(i + len);
      this._dispatch((h >> 4) & 0x0f, h & 0x0f, body);
    }
  }

  _dispatch(type, flags, body) {
    if (type === 2) { // CONNACK
      const w = this.waiters.get(0);
      if (w) { this.waiters.delete(0); w.resolve(body[1]); }
      return;
    }
    if (type === 9) { // SUBACK
      const id = (body[0] << 8) | body[1];
      const w = this.waiters.get(id);
      if (w) { this.waiters.delete(id); w.resolve(body[2]); }
      return;
    }
    if (type === 4) { // PUBACK
      const id = (body[0] << 8) | body[1];
      const w = this.waiters.get(id);
      if (w) { this.waiters.delete(id); w.resolve(true); }
      return;
    }
    if (type === 3) { // PUBLISH
      const qos = (flags >> 1) & 3;
      const n = (body[0] << 8) | body[1];
      const topic = body.slice(2, 2 + n).toString("utf8");
      let off = 2 + n;
      let pid = null;
      if (qos > 0) { pid = (body[off] << 8) | body[off + 1]; off += 2; }
      const payload = body.slice(off).toString("utf8");
      // ⚠️ QoS1 必须回 PUBACK，否则 broker 每 30s 重投同一帧
      // （实测：不 PUBACK 时平台把同一条 config.report 回包重发了十几遍）
      if (qos === 1 && pid !== null) {
        try { this.ws.send(Buffer.from([0x40, 0x02, (pid >> 8) & 0xff, pid & 0xff])); } catch (e) { }
      }
      if (this.onPub) this.onPub(topic, payload);
      return;
    }
  }

  subscribe(topic, qos = 1) {
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      this.waiters.set(id, { kind: "suback", resolve, reject });
      this.ws.send(pkt(8, 2, Buffer.concat([u16(id), str(topic), Buffer.from([qos])])));
    });
  }

  publish(topic, payload, qos = 1) {
    const id = this.nextId++;
    const vh = Buffer.concat([str(topic), qos > 0 ? u16(id) : Buffer.alloc(0)]);
    const buf = pkt(3, qos === 0 ? 0 : 2, Buffer.concat([vh, Buffer.from(payload, "utf8")]));
    if (qos === 0) { this.ws.send(buf); return Promise.resolve(true); }
    return new Promise((resolve, reject) => {
      this.waiters.set(id, { kind: "puback", resolve, reject });
      this.ws.send(buf);
    });
  }

  close() { try { this.ws.close(); } catch (e) { /* ignore */ } }
}

module.exports = { MqttWs, pkt, str, u16, varint };
