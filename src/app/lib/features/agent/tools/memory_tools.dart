/// 用户偏好的读写工具（方案 §4.7 三层分工 —— 只有「事实」走这里）。
///
/// 两个工具都归 [AgentToolKind.propose]：**画像变更必须让用户看得见**，
/// 端侧只负责把它送到服务端并如实回执，不在本地落盘（端侧无写权限是红线）。
///
/// 三道守门（都在执行体里，不靠 prompt 承诺）：
/// * key 必须小写 ascii（`^[a-z0-9_.:-]{1,48}$`）—— 端侧先校验，别拿中文白跑一趟；
/// * 「怎么做」（方法）与「有哪些取值」（数据）被 [memoryLayerViolation] 挡回，
///   并回填指路：方法写成技能、取值走词典；
/// * 写入回执必须带**删除路径** —— 只写不删等于把一次猜错永久固化成画像。
library;

import '../engine/agent_memory.dart';
import '../engine/agent_tool.dart';

const String kMemoryWriteToolName = 'memory.write';
const String kMemoryForgetToolName = 'memory.forget';

/// `memory.write` 上屏的那一句（唯一真源，2026-12-01 复核 D2 口径）。
///
/// 住在这里的理由与 `library.search` / `catalog.lookup` 同一条：真跑这一步时上屏的是
/// `tool.activityLabel`（`engine/agent_runner.dart:653` → `agent_bootstrap.dart:601`
/// → `ui/agent_view_model.dart:1652`「label 非空优先」），界面那张 `agentHumanToolLabel`
/// 表只对"没有引擎 label 的步骤"兜底 —— 两处各写一句，表里那句就是死字。
/// 判词：`test/agent_activity_label_single_source_test.dart`。
///
/// 为什么是「**这个**偏好」而不是「你的偏好」：这个工具**一次只记一条**（见下面
/// `description`：「一次只记一条；用户改主意了就更新同一条」），键名 + 值落的是**这一条**口味。
/// 「我记下了你的偏好」听上去像把整个画像重写了一遍，落点不对；而且界面表里那行
/// `memory_set`（方案 v5.5.16 抄上游 TongYi-Lite 的名字，端侧从没实现过）本来就写着同一句
/// 「我记下了你的偏好」，两句一模一样会让读代码的人以为这两条通道是一回事。
/// 「你的」在这里也不带信息 —— 这条通道读写的就是当前登录用户自己的画像，没有别人的偏好可言。
const String kMemoryWriteActivityLabel = '我记下了这个偏好';

/// 记下一条用户偏好（`PUT /v1/agent/memory`）。
AgentTool buildMemoryWriteTool({required AgentMemoryStore memory, int rank = 105}) {
  return AgentTool(
    name: kMemoryWriteToolName,
    activityLabel: kMemoryWriteActivityLabel,
    rank: rank,
    kind: AgentToolKind.propose,
    description: '当用户明确说出**只属于他本人的稳定口味**时记一条偏好'
        '（例如"我一般要 92 bpm""不要男声""喜欢偏暗的音色"）。'
        '不记：平台有哪些曲风/情绪/音色（那是词典）、也不记怎么做一份配方的步骤（那是技能）。'
        '键名必须是英文小写（如 tempo_pref、vocal_no_male），内容写在值里。'
        '一次只记一条；用户改主意了就更新同一条。',
    parameters: const {
      'type': 'object',
      'properties': {
        'key': {
          'type': 'string',
          'description': '英文小写键名（字母数字与 _ . : -），如 tempo_pref',
        },
        'value': {
          'type': 'string',
          'description': '一句话说清他要什么，例如「偏好 92 bpm 左右」',
        },
      },
      'required': ['key', 'value'],
    },
    isConcurrencySafe: (_) => false,
    execute: (ctx) async {
      final rawKey = ctx.stringArg('key');
      final value = ctx.stringArg('value');

      // 端侧先按服务端正则判死（api/agent.js:188）：中文键名跑一趟网络只会白等。
      final normalized = RemoteAgentMemory.normalizeKey(rawKey);
      if (!RemoteAgentMemory.isSafeKey(normalized)) {
        return ToolResult.error(
          '记不下这条：${RemoteAgentMemory.kBadKeyHint} '
          '（你刚才写的是「$rawKey」）',
          degradation: '偏好键名不合格已端侧拦下（未发请求）',
          // 屏幕那份：审计那句里的"键名/端侧/未发请求"是查事故的说法，给人看要说成人话。
          degradationNotice: '这条偏好没记上：那个名字不合规矩，我先拦下了，没去麻烦后台。',
        );
      }

      // 三层分工守门：数据走词典、方法走技能，偏好层不是垃圾桶。
      final violation = memoryLayerViolation(value);
      if (violation != null) {
        return ToolResult.error(violation,
            degradation: '内容属数据/方法层，已挡在偏好层外',
            degradationNotice: '这条没记进偏好：它是说法与步骤那一类，偏好那一层不收。');
      }

      final res = await memory.write(key: normalized, value: value);
      if (!res.ok) {
        return ToolResult.error(res.error.isEmpty ? '这条偏好没记上。' : res.error);
      }
      return ToolResult.json(
        {'key': res.key, 'requires_confirmation': false, 'removable': true},
        note: '已记下这条偏好（${res.key}），下次做歌时会照它来。'
            '这条对用户可见，也随时可以撤：用户说「忘掉这条」就把它删掉，'
            '对用户说话时不要念键名这类内部代号。',
      );
    },
  );
}

/// 抹掉一条用户偏好（`DELETE /v1/agent/memory/:key`）。
///
/// 存在的意义不是「方便」，而是**没有它这套画像机制就不该上线**：
/// 助手记下的偏好可能是一次猜错，用户必须能撤销。
AgentTool buildMemoryForgetTool({required AgentMemoryStore memory, int rank = 104}) {
  return AgentTool(
    name: kMemoryForgetToolName,
    activityLabel: '我把那条偏好撤掉了',
    rank: rank,
    kind: AgentToolKind.propose,
    description: '用户说某条偏好不是他要的、或让你忘掉某个口味时调用，'
        '把它从他的画像里删掉。删不掉要照实说，不要假装已经忘掉。',
    parameters: const {
      'type': 'object',
      'properties': {
        'key': {'type': 'string', 'description': '要删掉的偏好键名（英文小写）'},
      },
      'required': ['key'],
    },
    isConcurrencySafe: (_) => false,
    execute: (ctx) async {
      final rawKey = ctx.stringArg('key');
      final normalized = RemoteAgentMemory.normalizeKey(rawKey);
      if (!RemoteAgentMemory.isSafeKey(normalized)) {
        return ToolResult.error(
          '删不掉：${RemoteAgentMemory.kBadKeyHint}（你刚才写的是「$rawKey」）',
          degradation: '偏好键名不合格已端侧拦下（未发请求）',
          degradationNotice: '那条偏好没删掉：那个名字不合规矩，我先拦下了，没去麻烦后台。',
        );
      }
      final removed = await memory.remove(normalized);
      if (!removed) {
        return ToolResult.error(
          '「$normalized」这次没删掉（可能服务端没回话）。'
          '请如实告诉用户没删掉，别当作已经忘掉。',
          degradation: '删除失败：$normalized（服务端未确认）',
          // 屏幕那份不许念键名（`$normalized` 是内部代号，连模型那边都被叮嘱"别对用户念键名"），
          // 审计那份必须留着它 —— 两条数据，不是同一条删过字。
          degradationNotice: '那条偏好这次没删掉：后台没确认，我没把它当成已经删了。',
        );
      }
      return ToolResult.json(
        {'key': normalized, 'removed': true},
        note: '已经把这条偏好删掉了（$normalized），以后不会再拿它当依据。',
      );
    },
  );
}
