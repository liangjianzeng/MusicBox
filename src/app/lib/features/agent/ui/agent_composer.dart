import 'package:flutter/material.dart';

import '../../assistant/assistant_voice.dart';
import '../../create/creation_ui.dart';
import '../engine/agent_offline_copy.dart';
import 'agent_step_tile.dart';
import 'agent_view_model.dart';

/// 伴创输入区：打字 + 语音发送 + 显式「交给小助手」。
///
/// 语音复用 [AssistantVoiceButton]（`assistant_voice.dart:144`，此前全仓 0 调用方，
/// 在这里落地）：长按=本机识别、松手=出字，识别不了会给明确出路而不是空转。
/// 「交给小助手」是**显式**入口——不把用户困在总助手这一层：面板里那个只答本面板
/// 问题的小助手，得有个明说得出的门进去（方案 §2.1 两层助手）。
class AgentComposer extends StatefulWidget {
  const AgentComposer({
    super.key,
    required this.controller,
    this.input,
    this.voice,
    this.hintText = '想要什么样的歌，说人话就行…',
    this.autofocus = false,
  });

  final AgentUiController controller;

  /// 由宿主传入（语音识别的字要写回同一个输入框）；不传则自建。
  final TextEditingController? input;

  /// 为空则不出麦克风按钮（例如宿主没有语音能力时）。
  final AssistantVoiceController? voice;

  final String hintText;
  final bool autofocus;

  @override
  State<AgentComposer> createState() => _AgentComposerState();
}

class _AgentComposerState extends State<AgentComposer> {
  TextEditingController? _ownInput;
  final _focus = FocusNode();

  TextEditingController get _input =>
      widget.input ?? (_ownInput ??= TextEditingController());

  @override
  void dispose() {
    _ownInput?.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final t = _input.text.trim();
    if (t.isEmpty) return;
    final sent = await widget.controller.send(t);
    // 没真发出去（离线被闸门挡下）就**不许清框**：真机上按了发送、字没了、屏幕上
    // 什么都没发生 —— 那是"演"里最伤用户的一条。字留在框里，连上再点一次「重试」。
    if (sent) _input.clear();
  }

  /// 这颗钮此刻到底是「发送」还是「重试」。
  ///
  /// 两条来源，各自对应一种"失败要留一颗还能点的钮"：
  ///  · `offline` —— 断网那一屏（含离线卡场景），**框里有字也照样是重试**，与旧行为逐字一致；
  ///  · `lastFailedText != null` 且框是空的 —— 传输失败但**没亮离线卡**的那些档
  ///    （端侧自伤码：连上了、200 也拿到了，是我们没接住 —— 见 `kAgentSelfInflictedCodes`）。
  ///    框里有字时**发送优先**：不能拿用户刚打的新话去顶掉他上一次没成的原话。
  /// tap 时机会再判一次框内文字（本 widget 不监听输入，build 时的读数可能旧）。
  bool _retryMode(AgentUiState s, bool hasText) =>
      !s.busy && (s.offline || (!hasText && s.lastFailedText != null));

  void _onSendButton(AgentUiState s) {
    final hasText = _input.text.trim().isNotEmpty;
    if (_retryMode(s, hasText)) {
      widget.controller.retryLast();
      return;
    }
    if (!s.busy) _send();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller.listenable,
      builder: (context, _) => _body(context, widget.controller.snapshot),
    );
  }

  Widget _body(BuildContext context, AgentUiState state) {
    final v = widget.voice;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if ((state.error ?? '').isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 6, left: 2),
            child: Row(
              children: [
                const Icon(Icons.error_outline_rounded,
                    size: 14, color: CreationPalette.amber),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(
                    state.error!,
                    style: const TextStyle(
                      color: CreationPalette.amber,
                      fontSize: 11.5,
                      height: 1.35,
                    ),
                  ),
                ),
              ],
            ),
          ),
        if (v != null)
          ListenableBuilder(
            listenable: v,
            builder: (context, _) {
              final err = v.talkError;
              if (err == null) return const SizedBox.shrink();
              return Padding(
                padding: const EdgeInsets.only(bottom: 6, left: 2),
                child: Text(
                  err,
                  style: const TextStyle(
                    color: CreationPalette.muted,
                    fontSize: 11.5,
                    height: 1.35,
                  ),
                ),
              );
            },
          ),
        // 进行中状态（2026-11-28 真流式）：按下发送之后，输入区这一行就是"它还活着"的凭据。
        // 为什么放输入区而不是只放聊天区：聊天流可能被滚走，而**第一条消息之前聊天区还是空态**，
        // 那时上面根本没地方长字 —— 用户盯着的正是自己刚按下的这颗钮。
        // 读数只来自秒表本身（真实等待时长），界面上没有"预计几秒"这类编出来的承诺。
        if (state.busy)
          Padding(
            padding: const EdgeInsets.only(bottom: 6, left: 2),
            child: AgentThinkingTile(
              label: state.activityLabel ?? '助手在想…',
              clock: state.thinkingClock,
              showSpinner: false,
            ),
          ),
        Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Expanded(
              child: TextField(
                controller: _input,
                focusNode: _focus,
                autofocus: widget.autofocus,
                minLines: 1,
                maxLines: 4,
                textInputAction: TextInputAction.send,
                onSubmitted: (_) => _send(),
                style: const TextStyle(
                  fontSize: 14,
                  color: CreationPalette.text,
                  height: 1.4,
                ),
                decoration: creationFieldDecoration(
                  hint: widget.hintText,
                  dense: true,
                ),
              ),
            ),
            const SizedBox(width: 8),
            if (v != null) ...[
              AssistantVoiceButton(controller: v),
              const SizedBox(width: 6),
            ],
            _SendButton(
              state: state,
              retry: _retryMode(state, _input.text.trim().isNotEmpty),
              onTap: () => _onSendButton(state),
            ),
          ],
        ),
      ],
    );
  }
}

class _SendButton extends StatelessWidget {
  const _SendButton({
    required this.state,
    required this.retry,
    required this.onTap,
  });
  final AgentUiState state;

  /// 这一档是不是「重试」（判据在 `_AgentComposerState._retryMode`，
  /// 由它算好传进来 —— 按钮自己不再猜）。
  final bool retry;

  /// 「发送」/「重试」的唯一去处（重试 = `controller.retryLast`，把原话**原样**再发一次）。
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    // 连不上服务器的时候这颗钮**必须还是能点的**，并且不许灰：
    // 一颗灰掉的钮 = 用户只剩"杀掉进程重开"这一条路，而那正是老板判词里"感觉干不了活"。
    // （正在说话时仍按老口径给出"等它说完"的原因 —— 那是另一种忙，不是连不上。）
    final enabled = retry || !state.busy;
    return Semantics(
      button: true,
      // 「重试」这一档恒可点（离线时它是唯一的出路）；忙那一档照旧如实标不可点 + 给原因
      // （§11.6）。语义节点说的必须就是 InkWell 真做的事，否则读屏用户点到的是一颗空钮。
      enabled: enabled,
      label: retry ? kAgentRetryLabel : '发送',
      // 没亮离线卡的那档「重试」（端侧自伤码：连上了但我们没接住）**不许念"连不上服务器"** ——
      // 对拿到过 200 的一轮说"连不上"，与"超时被当断网"是同一类谎报。
      hint: retry
          ? (state.offline
              ? '连不上服务器，点这颗把刚才那句原样再发一次'
              : '点这颗把刚才那句原样再发一次')
          : (enabled ? null : '助手正在说话，等它说完再发'),
      child: Opacity(
        // 离线不是"没准备好"，不许用半透明把出路画成一件不能做的事。
        opacity: enabled ? 1 : .45,
        child: Material(
          color: CreationPalette.violet.withValues(alpha: .16),
          shape: const CircleBorder(),
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: enabled ? onTap : null,
            child: SizedBox(
              width: 42,
              height: 42,
              child: Icon(
                retry ? Icons.refresh_rounded : Icons.send_rounded,
                size: 19,
                color: CreationPalette.violetBright,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
