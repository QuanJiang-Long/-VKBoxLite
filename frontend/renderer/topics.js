//=====================================================================
// topics.js - 手动档生效的 Topic 常量 + 格式化辅助函数
//
// 与 lua/core/config.lua 里的 PLATFORM_* 一一对应。
// 改了 lua 那边要同步改这里。
//
// ⚠️ 2026-12-04: 老平台那套(U1~U7 / D1~D4)的 topic 模板整段摘掉了 ——
//   平台侧确认暂时用不了, 设备侧的收发已经全走 $vkbox/v1
//   (见 iot/vkboxlite_link.lua, topic 按绑定凭据现拼)。
//   平台档的 topic 由设备 R:BIND 报回来(前端「平台绑定」面板显示),
//   不再在这里编一份 —— 编出来也是错的(平台根本不听那条)。
//
// 剩下的只有手动档(manual)的两条:
//   手动档连的是用户自己的 broker, 和 platform 不是同一套逻辑 ——
//   它的 hello / 元数据还在往这两个 topic 发, 后端订着它们。
//   U1 hello  拉取握手, 一次
//   U2 info   元数据(拓扑), 网关建档
//
// 用法:
//   const t = window.VKBoxLiteTopics;
//   const hello = t.format(t.PLATFORM_HELLO_TOPIC, sn);
//   const lines = t.formatManualExtraTopics(sn);  // 手动档生效的额外 topic
//=====================================================================

const VKBoxLiteTopics = (function () {
  // 模板: 占位符用 {sn} (小写), 与 lua 那边 %s + format 一一对应
  const TOPICS = {
    // U1 (手动档)
    PLATFORM_HELLO_TOPIC: '/sys/thing/gw/config/hello/{sn}',
    // U2 (手动档: 元数据 + 拓扑共用一个 topic, 看 body 里有没有 nodes[] 区分)
    PLATFORM_INFO_TOPIC: '/sys/thing/gw/info/post/{sn}',
  };

  // 替换 {sn} 占位符; sn 为空时返回模板本身(不替换, 便于调试看)
  function format(tpl, sn) {
    if (!tpl) return '';
    if (!sn) return tpl;
    return tpl.replace(/\{sn\}/g, sn);
  }

  // 手动档额外生效的 topic 列表 (除用户自填的 pub_topic/sub_topic 之外,
  // 设备还会自动发的两条):
  //   U1 hello - 在 manual 模式下, ctrl.lua:76 调一次
  //   U2 meta  - 指纹变了 / 2min 兜底重发
  // 注: U2-topo (带 nodes) manual 不发; U3/U5/U6/U7 manual 不发
  //     (pub_platform gate); D1/D2/D3/D4 manual 不订 (走用户自填 sub_topic)
  function manualExtraTopics(sn) {
    if (!sn) return [];
    return [
      { code: 'U1', name: 'hello', topic: format(TOPICS.PLATFORM_HELLO_TOPIC, sn) },
      { code: 'U2', name: 'meta',  topic: format(TOPICS.PLATFORM_INFO_TOPIC, sn) },
    ];
  }

  // topic 列表格式化成多行字符串 (给前端 <pre> 显示)
  function formatListAsLines(items) {
    if (!items || items.length === 0) return '';
    // 取最宽的 code 标签做对齐 (U1..U7/D1..D4 都是 2 字符, D2n 3 字符, 差 1 格可接受)
    return items.map(it => `${it.code} (${it.name}): ${it.topic}`).join('\n');
  }

  return Object.assign({}, TOPICS, {
    format,
    manualExtraTopics,
    formatListAsLines,
  });
})();

if (typeof window !== 'undefined') window.VKBoxLiteTopics = VKBoxLiteTopics;
if (typeof module !== 'undefined') module.exports = VKBoxLiteTopics;
