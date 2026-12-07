// tools/watch_apply.js —— 盯设备日志里"平台下发 config.apply"这条链
//
// 用法: node tools\watch_apply.js [--mins 10] [--log <最新的 trace 文件>]
//
// 盯这些事件(按发生的顺序就是链路本身):
//   config.apply / apply      报文到了
//   poll started              落盘后轮询起来了(说明 60 点表生效)
//   Rx s1 ... rows=60         485 上一帧读回 60 个点
//   E/mem                     内存不够(那就白搭)
//   failed / FAIL             平台侧回执失败
const fs = require('fs');
const path = require('path');

const args = process.argv.slice(2);
function opt(n, d) { const i = args.indexOf('--' + n); return i >= 0 && args[i + 1] ? args[i + 1] : d; }
const MINS = parseInt(opt('mins', '10'), 10);

const LOGDIR = 'D:\\LuaTools\\log';
function newestLog() {
  const files = fs.readdirSync(LOGDIR).filter(f => /^trace_.*\.txt$/.test(f));
  files.sort();
  const last = files[files.length - 1];
  return path.join(LOGDIR, last);
}
const LOG = opt('log', '') || newestLog();

const RE = /(config\.apply|apply|poll started|Rx s1|E\/mem|not enough memory|failed|FAIL|revoke|report|revision|result|node\.register)/i;

console.log('盯日志: ' + LOG + '  (' + MINS + ' 分钟)');
let pos = fs.statSync(LOG).size;
const t0 = Date.now();
const timer = setInterval(() => {
  let size;
  try { size = fs.statSync(LOG).size; } catch (e) { return; }
  if (size > pos) {
    const fd = fs.openSync(LOG, 'r');
    const buf = Buffer.alloc(size - pos);
    fs.readSync(fd, buf, 0, buf.length, pos);
    fs.closeSync(fd);
    pos = size;
    for (const line of buf.toString('utf8').split(/\r?\n/)) {
      if (line.trim() && RE.test(line)) console.log(line);
    }
  }
  if (Date.now() - t0 > MINS * 60 * 1000) {
    clearInterval(timer);
    console.log('--- 盯完 ' + MINS + ' 分钟 ---');
    process.exit(0);
  }
}, 1000);
