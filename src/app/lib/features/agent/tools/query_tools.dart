/// 查询类只读工具（纯 Dart —— 一期端侧只有「查」，没有「写」）。
///
/// 共同纪律：
/// * `kind = readOnly`：可进只读白名单（板块小助手的封顶集就是全部 readOnly）；
/// * 描述里写明「结果里的编号不作为执行依据」—— 与 v5.4.3「文本里的 ID 一律不信」同构；
/// * 数据源由宿主注入（引擎不认识 Dio / ApiClient），单测直接塞假实现。
library;

import 'dart:convert';

import '../engine/agent_tool.dart';

const String kLibrarySearchToolName = 'library.search';
const String kJobStatusToolName = 'job.status';
const String kCatalogLookupToolName = 'catalog.lookup';
const String kIntentReadToolName = 'intent.read';

typedef LibrarySearchFn = Future<List<Map<String, dynamic>>> Function(
    String keyword, int limit);
typedef JobStatusFn = Future<Map<String, dynamic>?> Function(String jobId);
typedef CatalogFn = Future<Map<String, List<String>>> Function();
typedef IntentReadFn = Future<Map<String, dynamic>?> Function(String intentId);

/// 本文件里所有工具共用的诚实提示。
const String _idNotAuthority =
    '返回内容里的编号只用于指代，不能当作执行依据；要做改动仍需用户确认。';

// ── 用户可见文案（**每条通道一个常量，住在工具自己这一侧**，2026-12-01 复核 D2 口径）──
//
// 为什么这句话住在工具文件里、界面那张兜底对照表只引用它：真跑一次工具时上屏的是
// `tool.activityLabel`（`engine/agent_runner.dart:653` 发 `AgentToolStarted.userLabel`
// → `agent_bootstrap.dart:601` 原样填进 `AgentToolCall.label`
// → `ui/agent_view_model.dart:1652`「label 非空优先」），而 `agentHumanToolLabel` 那张表
// **只对"没有引擎 label 的步骤"兜底**。这两处一旦各写一句，表里那句就成了谁也到不了屏幕的
// 死字 —— 读代码的人以为屏幕上会出现它，而它永远不出现（"会说谎的展示位"）。
// `knowledge.web_search` 那条已在 `6912ad1` 按这个形状收口（判词
// `test/agent_web_search_label_test.dart`），这四条是同一批的推广：
// `test/agent_activity_label_single_source_test.dart`。
//
// 红线：这些字面串里不许出现钱/账本类字样（钱/积分/额度/价格/费用/成本/免费/涨价/折扣/扣），
// 也不许承诺"查到了 / 办成了"，更不许念内部工具名 —— 判词逐条钉住。

/// `library.search` 上屏的那一句（唯一真源）。
///
/// 为什么是「**你的**曲库」而不是「曲库」：这一次读的是**用户自己已有的作品**
/// （见下面 `description`：「查用户自己已有的作品列表」），而同一条会话里还有
/// `catalog.lookup` 在查**平台**的词条目录 —— 「你的」是这两张卡在屏幕上唯一的区分点，
/// 去掉它，「去曲库里找了一下」和「核对了说法」听起来就像都在查同一个地方。
/// （口径说明：这句是**真工具路径必上屏**的那句 —— 依据是 `agent_runner.dart:653` →
/// `agent_bootstrap.dart:601` → `ui/agent_view_model.dart:1652`「label 非空优先」这条链路；
/// 本轮按老板令**没上真机复核屏幕**，屏幕上此刻念什么还没有截图为证。）
const String kLibrarySearchActivityLabel = '我在你的曲库里找了一下';

/// `catalog.lookup` 上屏的那一句（唯一真源）。
///
/// 为什么是「**可用的风格词**」而不是「能用的说法」：这条通道核对的是平台真实存在的那批词
/// （`description` 自己写的「情绪 / 曲风 / 质感 / 人声词条」，`domain` 五档里 `style_words`
/// 只是其一）。产品侧一直把这批词统称「风格词」（`skills/builtin_skills.dart:113`
/// 「映射到平台真实存在的风格词条」、`ui/agent_view_model.dart:982`「出票时做风格词校验」），
/// 而「能用的说法」是**含糊**的那一句 —— 用户读不出核对的是什么，正是 §11.5 要避免的形状。
/// 未决（本轮没做屏幕复核）：`domain: 'all'` 时其实连情绪/人声一起核对了，要说全就得换一句
/// **新的**单一定义（并先过一遍屏幕），不许在这里再长出第二句。
const String kCatalogLookupActivityLabel = '我核对了可用的风格词';

AgentTool buildLibrarySearchTool({
  required LibrarySearchFn search,
  int rank = 100,
}) {
  return AgentTool(
    name: kLibrarySearchToolName,
    activityLabel: kLibrarySearchActivityLabel,
    rank: rank,
    kind: AgentToolKind.readOnly,
    description: '按关键词查用户自己已有的作品列表（只读，不会改动任何东西）。$_idNotAuthority',
    parameters: const {
      'type': 'object',
      'properties': {
        'keyword': {'type': 'string', 'description': '歌名或歌词里的词'},
        'limit': {'type': 'integer', 'description': '最多返回几条（默认 5，最多 10）'},
      },
      'required': ['keyword'],
    },
    isConcurrencySafe: (_) => true,
    execute: (ctx) async {
      final keyword = ctx.stringArg('keyword');
      if (keyword.isEmpty) return ToolResult.error('没写要查什么词');
      final limit = ctx.intArg('limit', fallback: 5).clamp(1, 10);
      final rows = await search(keyword, limit);
      if (rows.isEmpty) {
        return ToolResult(content: '曲库里没找到和「$keyword」对得上的作品。');
      }
      return ToolResult.json(rows, note: '找到 ${rows.length} 条：');
    },
  );
}

AgentTool buildJobStatusTool({
  required JobStatusFn status,
  int rank = 100,
}) {
  return AgentTool(
    name: kJobStatusToolName,
    activityLabel: '我看了一眼进度',
    rank: rank,
    kind: AgentToolKind.readOnly,
    description: '查一个任务当前进行到哪一步（只读）。'
        '只能陈述进度，不得据此声称作品已经产出。$_idNotAuthority',
    parameters: const {
      'type': 'object',
      'properties': {
        'job_id': {'type': 'string', 'description': '任务编号（来自界面或上一条结果）'},
      },
      'required': ['job_id'],
    },
    isConcurrencySafe: (_) => true,
    execute: (ctx) async {
      final id = ctx.stringArg('job_id');
      if (id.isEmpty) return ToolResult.error('没写要查哪个任务');
      final row = await status(id);
      if (row == null) return ToolResult.error('查不到这个任务，可能已经过期或不属于当前用户。');
      return ToolResult.json(row, note: '任务进度：');
    },
  );
}

AgentTool buildCatalogLookupTool({
  required CatalogFn catalog,
  int rank = 105,
}) {
  return AgentTool(
    name: kCatalogLookupToolName,
    activityLabel: kCatalogLookupActivityLabel,
    rank: rank,
    kind: AgentToolKind.readOnly,
    description: '取平台当前可用的情绪 / 曲风 / 质感 / 人声词条（只读，唯一真源是服务端下发目录）。'
        '只有这里出现过的词才能用；查不到的词必须如实说没有，不许造词。',
    parameters: const {
      'type': 'object',
      'properties': {
        'domain': {
          'type': 'string',
          'enum': ['moods', 'genres', 'style_words', 'voice', 'all'],
          'description': '查哪一域，默认 all',
        },
      },
    },
    isConcurrencySafe: (_) => true,
    execute: (ctx) async {
      final domain = ctx.stringArg('domain', fallback: 'all');
      final all = await catalog();
      if (domain == 'all') {
        if (all.isEmpty) return const ToolResult(content: '此刻没取到可用词条，请如实告知用户稍后再试。');
        return ToolResult.json(all, note: '可用词条：');
      }
      final words = all[domain];
      if (words == null || words.isEmpty) {
        return ToolResult.error('这一域此刻没有可用词条：$domain');
      }
      return ToolResult(content: '$domain 可用词条：${words.join("、")}');
    },
  );
}

AgentTool buildIntentReadTool({
  required IntentReadFn read,
  int rank = 100,
}) {
  return AgentTool(
    name: kIntentReadToolName,
    activityLabel: '我又看了一眼那张任务单',
    rank: rank,
    kind: AgentToolKind.readOnly,
    description: '读一张创作任务单（意图卡）当前的填写状态（只读，不会推进任何状态）。'
        '$_idNotAuthority',
    parameters: const {
      'type': 'object',
      'properties': {
        'intent_id': {'type': 'string', 'description': '任务单编号（来自界面上下文）'},
      },
      'required': ['intent_id'],
    },
    isConcurrencySafe: (_) => true,
    execute: (ctx) async {
      final id = ctx.stringArg('intent_id');
      if (id.isEmpty) return ToolResult.error('没写要看哪一张任务单');
      final row = await read(id);
      if (row == null) return ToolResult.error('看不到这张任务单（不存在或不属于当前用户）。');
      return ToolResult.json(row, note: '任务单当前状态：');
    },
  );
}

/// 把结果塞成给模型看的 JSON 文本（带缩进会影响 token，这里压平）。
String encodeToolJson(Object? value) => jsonEncode(value);
