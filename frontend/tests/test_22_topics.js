// test_22_topics.js
//
// 22-fix: 测 topics.js 的核心功能
// ⚠️ 2026-12-04: 老平台那套(U1~U7 / D1~D4)的 topic 模板已摘掉 ——
//   平台侧确认暂时用不了, 设备侧收发全走 $vkbox/v1。
//   topics.js 里只剩【手动档】的两条 (U1 hello + U2 meta): 手动档连的是
//   用户自己的 broker, 和 platform 不是同一套逻辑, 这两条后端订着。
//   平台档的 topic 由设备 R:BIND 报回来(前端「平台绑定」面板显示)。
//
//   现在测的是:
//   - 只剩 2 个 PLATFORM_* 常量 (HELLO / INFO), 退役的那些【必须已经不在】
//   - format 替换 {sn}
//   - manualExtraTopics 返回 2 条 (U1 hello + U2 meta)
//   - platformExtraTopics / sniffExtraTopics 已不存在(不能被误用)
//   - formatListAsLines 输出多行

const { assertEq } = require('./setup');

// topics.js 是浏览器全局 (window.VKBoxLiteTopics), 也支持 CommonJS (module.exports)
const VKBoxLiteTopics = require('../renderer/topics');

const SN = 'VK20261016001';

// 测 1: 保留的两个常量都在
const expected = ['PLATFORM_HELLO_TOPIC', 'PLATFORM_INFO_TOPIC'];
for (const k of expected) {
  assertEq(typeof VKBoxLiteTopics[k] === 'string' && VKBoxLiteTopics[k].length > 0, true, `${k} 存在且非空`);
}

// 测 1.2: 老平台协议那批常量【必须已经摘掉】(平台侧暂时用不了)
//   留着它们 = 前端还在编一堆没人用的地址, 现场照着订什么都收不到。
const retired = [
  'PLATFORM_RES_TOPIC', 'PLATFORM_PUB_TOPIC', 'PLATFORM_EVENT_TOPIC',
  'PLATFORM_REPLY_TOPIC', 'PLATFORM_FPOST_TOPIC', 'PLATFORM_GET_TOPIC',
  'PLATFORM_FUNC_TOPIC', 'PLATFORM_FUNC_NODE_TOPIC',
  'PLATFORM_PSET_TOPIC', 'PLATFORM_PGET_TOPIC',
];
for (const k of retired) {
  assertEq(VKBoxLiteTopics[k], undefined, `${k} 已摘掉(老平台协议)`);
}

// 测 1.3: 退役的两个列表函数也不能留(留着前端还会去调)
assertEq(typeof VKBoxLiteTopics.platformExtraTopics, 'undefined',
  'platformExtraTopics 已摘掉(平台档 topic 走 $vkbox/v1, 由 R:BIND 报)');
assertEq(typeof VKBoxLiteTopics.sniffExtraTopics, 'undefined',
  'sniffExtraTopics 已摘掉(sniff 连用户自己的 broker, 不订平台下行)');

// 测 2: format 替换 {sn}
assertEq(
  VKBoxLiteTopics.format(VKBoxLiteTopics.PLATFORM_HELLO_TOPIC, SN),
  '/sys/thing/gw/config/hello/' + SN,
  'format 替换 {sn}'
);
assertEq(
  VKBoxLiteTopics.format(VKBoxLiteTopics.PLATFORM_HELLO_TOPIC, ''),
  '/sys/thing/gw/config/hello/{sn}',
  'format 空 sn 返回原模板'
);
assertEq(
  VKBoxLiteTopics.format(VKBoxLiteTopics.PLATFORM_HELLO_TOPIC, null),
  '/sys/thing/gw/config/hello/{sn}',
  'format null sn 返回原模板'
);
assertEq(
  VKBoxLiteTopics.format(null, SN),
  '',
  'format 空模板返回空串'
);

// 测 3: manualExtraTopics 返回 2 条
const extras = VKBoxLiteTopics.manualExtraTopics(SN);
assertEq(extras.length, 2, 'manualExtraTopics 返回 2 条');
assertEq(extras[0].code, 'U1', '第 1 条是 U1');
assertEq(extras[0].name, 'hello', 'U1 名称是 hello');
assertEq(extras[0].topic, '/sys/thing/gw/config/hello/' + SN, 'U1 topic 带 SN');
assertEq(extras[1].code, 'U2', '第 2 条是 U2');
assertEq(extras[1].name, 'meta', 'U2 名称是 meta');
assertEq(extras[1].topic, '/sys/thing/gw/info/post/' + SN, 'U2 topic 带 SN');

// 测 4: manualExtraTopics 空 SN 返回空数组
assertEq(VKBoxLiteTopics.manualExtraTopics('').length, 0, '空 SN 返回空数组');
assertEq(VKBoxLiteTopics.manualExtraTopics(null).length, 0, 'null SN 返回空数组');

// 测 5: formatListAsLines 输出多行
const lines = VKBoxLiteTopics.formatListAsLines(extras);
assertEq(lines.indexOf('\n') >= 0, true, '输出包含换行');
assertEq(lines.split('\n').length, 2, '输出正好 2 行');
assertEq(lines.indexOf('U1 (hello):') >= 0, true, '第 1 行以 "U1 (hello):" 开头');
assertEq(lines.indexOf('U2 (meta):') >= 0, true, '第 2 行以 "U2 (meta):" 开头');
assertEq(VKBoxLiteTopics.formatListAsLines([]), '', '空数组返回空串');

console.log('PASS: 22-fix - topics.js 2 个常量(手动档) + format + manualExtraTopics + formatListAsLines 全部通过');
