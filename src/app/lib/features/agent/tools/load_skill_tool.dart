/// `load_skill` 工具（纯 Dart —— 方案 §4.7 缺口 A 的修复点）。
///
/// 上游 TongYi-Lite 的 `load_skill_tool.dart` 只有一句 `provider.skillText(name)`：
/// **同会话重复调用就把 40~90 行正文重复注入 N 次**。伴创一次创作要串 5~6 个技能，
/// 上下文很快被吃光 —— 那是「智能体越用越笨」的典型来源。
///
/// 这里必须**按会话去重**（验收 ㉘）：同一会话第二次装载同一技能，只返回
/// 「本会话已装载」+ 一行摘要，**不再返回全文**。
///
/// 另一条端到端纪律（V35-㉑b）：目录里出现的每个技能都必须真的能从这里取到 body
/// —— 上游曾经「只注入目录、body 永远没有调用方」，整条链路断了却无人发现。
library;

import '../engine/agent_tool.dart';
import '../skills/skill_provider.dart';

/// 注册名（UI 的「技能已加载」状态点按它匹配）。
const String kLoadSkillToolName = 'load_skill';

/// 已装载时的提示语（单测按「不含全文」断言）。
const String kAlreadyLoadedHint = '本会话已装载';

/// `load_skill` 这一步**通用那一句**（唯一真源，2026-12-01 复核过才并的）。
///
/// 形状与前三个工具不同，这一句的用途要说清 —— 它不是"这张卡最终念的话"：
/// * 卡**最终**念的是点名那一句 `翻出《曲风配方》这份做法`，由
///   `ui/agentManualCardText` 独家产出（`ui/agent_view_model.dart:1746` 在
///   `StepManualLoaded` 时改标题）。**通用句与点名句是刻意两套，判词钉着不许谁改成一样。**
/// * 这一句通用话管的是"还不知道是哪一份"的那些时刻：卡片刚开的一瞬
///   （`engine/agent_runner.dart:653` 把它交给 `AgentToolStarted.userLabel`）、
///   以及**结果没回来 / 正文没取到**的那几条 —— 引擎只在 `!result.isError` 时才补
///   `AgentSkillLoaded`（`engine/agent_runner.dart:696`），失败那条卡一辈子拿不到真名。
///
/// 旧注释里那句「同屏三张卡都念这一句 = 不知所谓」今天**不再成立**，所以界面表里那句
/// 另一套话「翻出本机自带的一份做法」已并到这里（复核证据与判词见
/// `test/agent_activity_label_single_source_test.dart` 的 load_skill 组）：
///  · 步骤流 2026-11-29 起收起态只摆「最新一条 (+钉住的 job 那一条)」，三张并排要先点「看」
///    （`ui/agent_step_tile.dart:505-511`）；
///  · 成功的卡会被逐张点名，念的不是同一句（`ui/agent_view_model.dart:1742-1760`）；
///  · 手册份数也不再是"三"：2026-12-01 起服务端下发层真合进来了
///    （`skills/agent_skills_refresh.dart`），份数是 N；
///  · 而「本机自带」今天对**服务端下发那份正文**（`GET /v1/agent/skills/:name`，见下面
///    `skillTextAsync` 那一跳）是假的 —— 真要说"没出网"的地方是状态字
///    「本机自带，没问过服务器」（`engine/agent_offline_copy.dart:58`，`truth=localOnly`）。
const String kLoadSkillActivityLabel = '我翻出这套做法';

AgentTool buildLoadSkillTool({
  required SkillProvider skills,
  required SkillLoadLedger ledger,
  int rank = 120,
}) {
  final names = skills.catalog.map((s) => s.name).toList();
  return AgentTool(
    name: kLoadSkillToolName,
    activityLabel: kLoadSkillActivityLabel,
    rank: rank,
    kind: AgentToolKind.readOnly,
    description: '取一份创作手册（技能）的完整指引，然后按指引执行。'
        '当任务匹配 <available_skills> 里某条的「适用」时调用它；'
        '同一会话里已经装载过的不必重复装载。'
        '可用技能：${names.isEmpty ? "（本轮没有可装载的技能）" : names.join("、")}。',
    parameters: const {
      'type': 'object',
      'properties': {
        'name': {
          'type': 'string',
          'description': '技能名（必须来自 <available_skills> 目录）',
        },
      },
      'required': ['name'],
    },
    // 装载是纯读，不改任何业务态；但为了与「出网即副作用」的规矩一致，仍声明可并发。
    isConcurrencySafe: (_) => true,
    execute: (ctx) async {
      final name = ctx.stringArg('name');
      if (name.isEmpty) {
        return ToolResult.error('没写要装载哪一份手册（name 是必填的技能名）');
      }
      final skill = skills.byName(name);
      if (skill == null) {
        return ToolResult.error('没有这份手册：$name。'
            '本轮可用的只有：${names.isEmpty ? "（无）" : names.join("、")}');
      }
      if (!skills.loadable(name)) {
        // 三态启用（方案 §4.3）：未勾选 / 不可见的技能连装载都不该发生。
        return ToolResult.error('「$name」此刻没启用，用不了。'
            '要用的话请用户先在「我的 → 智能体技能」里勾选它。');
      }

      // ① 同会话去重：第二次只回摘要，绝不重发全文。
      if (ledger.isLoaded(ctx.scopeKey, name)) {
        return ToolResult(
          content: '「$name」$kAlreadyLoadedHint，请按上文的指引执行，不必再取一次。\n'
              '一句话要点：${skill.oneLine}',
          data: {'name': name, 'deduped': true},
        );
      }
      // ② 正文按需取：服务端下发的目录只有 name/description，正文走
      //    GET /v1/agent/skills/:name（V35-⑧⑨ 钉住目录不含 body）。
      final text = await skills.skillTextAsync(name);
      if (text.trim().isEmpty) {
        // 目录里有、正文取不到 = 链路断了：如实报错 + 记一次可归因降级，
        // 绝不拿目录里的一行摘要冒充正文，也不静默少做一步。
        return ToolResult.error(
          '「$name」的正文这次没取到（下发没送达或为空），我按没有这份指引处理，'
          '并按通用规矩谨慎执行。',
          degradation: '正文取用失败：$name（服务端未返回 body，已按无指引降级）',
        );
      }
      ledger.markLoaded(ctx.scopeKey, name);
      return ToolResult(
        content: text,
        data: {'name': name, 'deduped': false},
      );
    },
  );
}
