/// 离线 / 没拿到结果时那张**说人话**的卡（2026-11-28 离线降级整改，新建文件）。
///
/// 它替换的是真机上那一屏：顶部红横幅说连不上服务器，底下却挂着绿卡「办好了」，
/// 气泡里再冒一句自我介绍。那张卡要一次性交代四件事（文案全部来自
/// `engine/agent_offline_copy.dart`，本文件只管排布 —— 一句话两个版本就是这轮要收的病）：
///  1. 现在连不上、连的是哪个地址；
///  2. 这一轮**能**干什么、**不能**干什么；
///  3. 上面那些旧卡是上一次连上时办的，不是这一轮；
///  4. 一颗**还能点**的「重试」（外加「改地址」，别逼人去清数据）。
///
/// 接线（lead 落地时只接这一处，`AgentCocreatePage._body` 里 `state.offline` 为真时替换聊天流上方）：
/// ```dart
/// if (state.offline)
///   AgentOfflineCardTile(
///     card: agentOfflineCard(serverUrl: url, staleCards: state.steps.length),
///     onRetry: ctrl.retryLast,
///     onEditAddress: () => editServerUrl(context, ref),
///   ),
/// ```
library;

import 'package:flutter/material.dart';

import '../../create/creation_ui.dart';
import '../engine/agent_offline_copy.dart';

/// 一张离线卡。两条列表都用小标题分开 —— "当前可使用本地功能"那种含糊话不算交代。
class AgentOfflineCardTile extends StatelessWidget {
  const AgentOfflineCardTile({
    super.key,
    required this.card,
    this.onRetry,
    this.onEditAddress,
  });

  final AgentOfflineCard card;
  final VoidCallback? onRetry;
  final VoidCallback? onEditAddress;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(11, 10, 11, 6),
      decoration: BoxDecoration(
        color: CreationPalette.raised,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: CreationPalette.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.wifi_off_rounded,
                  size: 15, color: CreationPalette.amber),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  card.headline,
                  style: const TextStyle(
                    color: CreationPalette.text,
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    height: 1.4,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            card.body,
            style: const TextStyle(
              color: CreationPalette.muted,
              fontSize: 12.5,
              height: 1.45,
            ),
          ),
          const SizedBox(height: 8),
          _Lines(label: '现在还能', lines: card.canLines, icon: Icons.check_rounded),
          const SizedBox(height: 4),
          _Lines(
              label: '这会儿办不成',
              lines: card.cannotLines,
              icon: Icons.close_rounded),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              if (onEditAddress != null)
                TextButton(
                  onPressed: onEditAddress,
                  child: Text(
                    card.addressLabel,
                    style: const TextStyle(
                        fontSize: 12, color: CreationPalette.muted),
                  ),
                ),
              if (card.hasRetry && onRetry != null)
                Semantics(
                  button: true,
                  enabled: true,
                  label: '${card.retryLabel}：把刚才那句原样再发一次',
                  child: TextButton(
                    onPressed: onRetry,
                    child: Text(
                      card.retryLabel,
                      style: const TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                          color: CreationPalette.violetBright),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _Lines extends StatelessWidget {
  const _Lines({required this.label, required this.lines, required this.icon});

  final String label;
  final List<String> lines;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    if (lines.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(
            color: CreationPalette.faint,
            fontSize: 11,
            fontWeight: FontWeight.w700,
          ),
        ),
        for (final l in lines)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 2, right: 5),
                  child: Icon(icon, size: 11, color: CreationPalette.faint),
                ),
                Expanded(
                  child: Text(
                    l,
                    style: const TextStyle(
                      color: CreationPalette.muted,
                      fontSize: 11.5,
                      height: 1.4,
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}
