import 'package:flutter/material.dart';

import '../../create/creation_ui.dart';
import 'agent_view_model.dart';
import 'ask_card.dart';

/// 提问卡片区（压缩版）。2026-11-28 老板判词的直接对症：
/// 「卡片提问占的位置太多，智能体消息没啥位置看了」—— 卡是**问用户的话**，
/// 不是主角；主角是上面那列助手说的话。所以这一屏的原则只有一条：
/// **一题 = 题干 + 选项**，其它同义复读的行一律不进屏。
///
/// 与 `ask_card.dart` **原** `AgentAskSection`（旧卡片区，2026-11-29 作为死代码删除，
/// 见该文件末尾备注；卡片本体 `AgentAskCard` 照用，不动它的文件 —— 回显、语义节点、
/// 跳过钮都长在它身上，是既有验收）的差别：
///
/// 1. **引导语只念一遍**。原来同一句话上屏两次：本区顶部一行 `state.askLead`，
///    第一张卡里又用 `leading:` 把**同一个字符串**再念一遍（[AgentAskCard] 里
///    `leading ?? hint` 那一行）。现在卡片的 `leading` 一律不传，引导语在本区顶部
///    一行念完。
/// 2. **同义复读的补充行不进屏**。卡上那条 `note`/`hint` 小字与题干、与引导语
///    说的是同一件事时（服务端与模型写的就是复述句），剥掉 —— 一句话念两遍不叫解释。
///    判据是**去标点后的等值/包含**，只在"确实重复"时删，不拿它当挡箭牌删掉真信息。
/// 3. **标题区压成一行**。原来「先定这几件事」一行 + 引导语一行 = 两行才说到正题；
///    现在一行：左边引导语（没有就退到「先定这几件事」），右边还差几题。
class AgentAskPanel extends StatelessWidget {
  const AgentAskPanel({
    super.key,
    required this.state,
    required this.controller,
    this.maxQuestions = kAgentAskBudget,
    this.cardKeys,
  });

  final AgentUiState state;
  final AgentUiController controller;
  final int maxQuestions;

  /// 页面要把"第一道还没答的题"滚到眼前时借的把手（缺陷 C，见 `agent_cocreate_page`）。
  ///
  /// 只是把每题那张卡的 key 换成页面持有的 [GlobalKey]，卡本体、题干、选项、回显、
  /// 跳过钮一个字都不动；不传就还是原来那颗 `ValueKey('ask_<q_idx>')`。
  final Map<int, GlobalKey>? cardKeys;

  /// 没给引导语时的区头（沿用原来那三个字，不新造说法）。
  static const String _fallbackHead = '先定这几件事';

  @override
  Widget build(BuildContext context) {
    final qs = state.questions.length <= maxQuestions
        ? state.questions
        : state.questions.sublist(0, maxQuestions);
    if (qs.isEmpty) return const SizedBox.shrink();
    final lead = (state.askLead ?? '').trim();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _head(lead),
        const SizedBox(height: 8),
        for (var i = 0; i < qs.length; i++) ...[
          AgentAskCard(
            key: cardKeys?[qs[i].qIdx] ?? ValueKey('ask_${qs[i].qIdx}'),
            // 重复的说明行在这儿剥掉（见文件头第 2 条），题干与选项一个字不动。
            question: _lean(qs[i], lead),
            selectedIdx: state.answers[qs[i].qIdx],
            skipped: state.skipped.contains(qs[i].qIdx),
            enabled: !state.askLocked && !state.busy,
            disabledReason: state.askLocked
                ? '已经交给你拍板过了，这一轮不再改'
                : '助手还在说话，说完就能选',
            // 引导语不在卡里念第二遍（见文件头第 1 条）。
            leading: null,
            onSelect: (optIdx) => controller.selectOption(qs[i].qIdx, optIdx),
            onSkip: state.skipped.contains(qs[i].qIdx)
                ? null
                : () => controller.skipQuestion(qs[i].qIdx),
          ),
          if (i != qs.length - 1) const SizedBox(height: 8),
        ],
      ],
    );
  }

  /// 区头：**一行**。左边是助手要对用户说的那句话，右边是还欠几题。
  Widget _head(String lead) {
    return Row(
      children: [
        Container(
          width: 3,
          height: 13,
          decoration: BoxDecoration(
            color: CreationPalette.violet,
            borderRadius: BorderRadius.circular(2),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            lead.isEmpty ? _fallbackHead : lead,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: CreationPalette.text,
              fontSize: 13.5,
              fontWeight: FontWeight.w800,
              height: 1.3,
            ),
          ),
        ),
        const SizedBox(width: 8),
        Text(
          state.unansweredCount == 0 ? '都齐了' : '还差 ${state.unansweredCount} 题',
          style: const TextStyle(
            color: CreationPalette.faint,
            fontSize: 11,
            height: 1.3,
          ),
        ),
      ],
    );
  }

  /// 把"同一句话说两遍"的那条补充行剥掉：与题干或与引导语重复的 `note` 不上屏。
  /// 不重复的一律原样留着 —— 这条只管复读，不管删信息。
  AgentAskQuestion _lean(AgentAskQuestion q, String lead) {
    final extra = (q.hint ?? '').trim();
    if (extra.isEmpty) return q;
    final t = _norm(q.title);
    final e = _norm(extra);
    final l = _norm(lead);
    final dupTitle = t.isNotEmpty && (e == t || e.contains(t) || t.contains(e));
    final dupLead = l.isNotEmpty && (e == l || e.contains(l) || l.contains(e));
    if (!dupTitle && !dupLead) return q;
    return AgentAskQuestion(
      qIdx: q.qIdx,
      title: q.title,
      options: q.options,
      recommendedIdx: q.recommendedIdx,
      hint: null,
    );
  }

  /// 比对用：去掉空白与中西标点，避免「想要什么情绪？」和「想要什么情绪」被判成两句。
  static String _norm(String s) {
    const punct = ' \t\n\r　，。、！？：；：·…—－-（）()「」『』【】《》“”"\'‘’*_,.;:!?\'';
    final b = StringBuffer();
    for (final r in s.runes) {
      final c = String.fromCharCode(r);
      if (!punct.contains(c)) b.write(c);
    }
    return b.toString().toLowerCase();
  }
}
