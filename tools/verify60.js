// tools/verify60.js —— platform 档「60 点落盘」验收(串口自动)
//
// 为什么要有这个脚本: 这一步的结论要能【重复跑】, 不能靠"发一条看一眼"。
//   一次测试有效果不代表已经成功了 —— 同一件事要连着跑几次都出同一个结果。
//
// 跑的指令(全部走【不加载命令层】的轻量路径, 免得把 42KB 的 svc/cmd 拉进来
// 把内存状态搅乱 —— platform 档的池子本来就紧, 命令层一进来就量不出真相):
//   1) R:MEM            落盘前的池子状态(空闲/最大连续块)
//   2) W:APPLYTEST=<n>  造一份 n 点的 config.apply 走【真链路】落盘
//   3) R:MEM            落盘后的池子状态
//
// 用法:
//   node tools\verify60.js [--n 60] [--port COM4] [--rounds 1]
const path = require('path');
const { SerialPort } = require(path.join(__dirname, '..', 'frontend', 'node_modules', 'serialport'));

const args = process.argv.slice(2);
function opt(name, dflt) {
  const i = args.indexOf('--' + name);
  return i >= 0 && args[i + 1] ? args[i + 1] : dflt;
}
const PORT = opt('port', process.env.VKBOX_PORT || 'COM4');
const N = opt('n', '60');
const ROUNDS = parseInt(opt('rounds', '1'), 10);
const BAUD = 115200;

function withPort(fn) {
  return new Promise((resolve, reject) => {
    const port = new SerialPort({ path: PORT, baudRate: BAUD, autoOpen: false });
    let buf = '';
    let waiter = null;
    port.on('data', (d) => {
      buf += d.toString('utf8');
      if (waiter && buf.indexOf('\n') >= 0) {
        const line = buf.split('\n')[0].replace(/\r$/, '');
        buf = buf.slice(buf.indexOf('\n') + 1);
        const w = waiter; waiter = null;
        w.resolve(line);
      }
    });
    port.on('error', reject);
    port.open((err) => {
      if (err) return reject(err);
      const ask = (cmd, ms) => new Promise((res) => {
        buf = '';
        const t = setTimeout(() => { if (waiter) { waiter = null; res(null); } }, ms);
        waiter = { resolve: (v) => { clearTimeout(t); res(v); } };
        port.write(cmd + '\r\n');
      });
      fn(ask)
        .then((v) => { try { port.close(); } catch (e) {} resolve(v); })
        .catch((e) => { try { port.close(); } catch (e) {} reject(e); });
    });
  });
}

function parseMem(line) {
  if (!line) return null;
  const m = /lua:(\d+)\/(\d+)/.exec(line);
  const mx = /max:(\d+)/.exec(line);
  const fl = /fail:(\d+)/.exec(line);
  const mode = /mode:(\w+)/.exec(line);
  return {
    mode: mode ? mode[1] : '?',
    used: m ? parseInt(m[1], 10) : -1,
    total: m ? parseInt(m[2], 10) : -1,
    max: mx ? parseInt(mx[1], 10) : -1,
    fail: fl ? parseInt(fl[1], 10) : -1,
    raw: line,
  };
}

(async () => {
  let bad = 0;
  await withPort(async (ask) => {
    for (let r = 1; r <= ROUNDS; r++) {
      console.log('=== 第 ' + r + ' 轮 ===');
      const before = parseMem(await ask('R:MEM', 15000));
      console.log('  落盘前 R:MEM : ' + (before ? before.raw : '(无应答)'));
      if (!before) { bad++; continue; }

      const t0 = Date.now();
      const rep = await ask('W:APPLYTEST=' + N, 90000);
      const dt = Date.now() - t0;
      console.log('  APPLYTEST    : ' + (rep || '(无应答)') + '   (' + dt + 'ms)');
      const ok = !!rep && rep.indexOf('RET:APPLYTEST=OK') === 0;
      if (!ok) bad++;

      const after = parseMem(await ask('R:MEM', 15000));
      console.log('  落盘后 R:MEM : ' + (after ? after.raw : '(无应答)'));
      if (before && after) {
        console.log('  空闲 ' + (before.total - before.used) + ' -> ' + (after.total - after.used)
          + ' | 最大连续块 ' + before.max + ' -> ' + after.max);
      }
    }
  });
  console.log(bad ? '=== 判定: 有 ' + bad + ' 项不通过 ===' : '=== 判定: 全通过 ===');
  process.exit(bad ? 1 : 0);
})().catch((e) => { console.error('失败:', e && e.message ? e.message : e); process.exit(2); });
