/// 「我的」页里那格**端侧搜索**开关（2026-11-30，补老板点名的那条缺失把手）。
///
/// 老板原话：「tongyilite 的智能体和端侧搜索能力借鉴，移植的时候居然少了端侧搜索的端侧
/// 配置开关和设置。我的里根本没有，用户怎么控制端侧搜索」。
///
/// 三条不许：
///  1. **不许端上默认开** —— 无偏好记录时读到关（`Prefs.agentWebSearchEnabled` 缺省 false，
///     与服务端运营位 `agentWebSearch` 的 `on=0, gray=0` 同一个方向）；
///  2. **不许只在屏幕上摆个开关而工具照挂** —— 判据只有一处
///     （`features/agent/agent_web_search.dart` 的 `agentWebSearchAllowed`：用户开关 ∧ 服务端
///     运营位），装配与会话每回合都按它现取重挂，这里不参与任何判定，只读 + 只写那一个偏好；
///  3. **一个字都不提钱** —— 这一格的文案里不许出现钱/账本类字样，也不许暗示"能用几次"
///     （判词逐字扫这几条文案，见 `test/agent_web_search_toggle_test.dart` 判词⑤）。
///
/// 位置：刻意做成**独立一格**放在「构建号」那格上面，不塞进构建号（那是纯只读取证格），
/// 也不动「服务器地址」那一格。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../agent/agent_web_search.dart';

/// 端侧搜索这一格。
class AgentWebSearchSettingsCard extends ConsumerWidget {
  const AgentWebSearchSettingsCard({super.key});

  // 判词靠这些 key 定位（不靠文案字面去找控件；文案只被语义断言用）。
  static const Key rowKey = Key('me-agent-web-search-row');
  static const Key switchKey = Key('me-agent-web-search-switch');
  static const Key stateKey = Key('me-agent-web-search-state');
  static const Key noteKey = Key('me-agent-web-search-note');
  static const Key serverOffKey = Key('me-agent-web-search-server-off');

  // ── 文案：**真源在 `features/agent/agent_web_search.dart`**（2026-11-30 老大拍板）。
  // 这里只留同名转发，让界面读起来顺口、也让已引这两个名字的调用方（复刻档那颗钮的指引、
  // 判词⑤）不必跟着搬家 —— 转引不是复制：改文案只会从 agent 那一处改起，不会两处各写一个名字。
  static const String titleCopy = kAgentWebSearchSwitchTitle;
  static const String noteCopy = kAgentWebSearchNoteCopy;
  static const String serverOffCopy = kAgentWebSearchServerOffCopy;

  /// 状态字。四种组合各说各的真相，特别是「用户拧开了、但后台那条闸还关着」这一格：
  /// 那里必须写"未生效"，不许因为开关的滑块在右就把它演成"已开启"。
  static String stateCopy({required bool allowed, required bool serverOn}) =>
      agentWebSearchStateCopy(allowed: allowed, serverOn: serverOn);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final userOn = ref.watch(agentWebSearchPrefProvider);
    final serverOn = ref.watch(agentWebSearchServerFlagProvider);
    final allowed = ref.watch(agentWebSearchAllowedProvider);

    void flip(bool v) {
      if (!serverOn) return; // 双保险：闸关着时那颗钮本来就是灰的、点不动
      ref.read(agentWebSearchPrefProvider.notifier).setEnabled(v);
    }

    return Card(
      margin: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ListTile(
            key: rowKey,
            leading: const Icon(Icons.public),
            title: const Text(titleCopy),
            subtitle: Text(
              stateCopy(allowed: allowed, serverOn: serverOn),
              key: stateKey,
              style: const TextStyle(fontSize: 12),
            ),
            // 服务端关着 ⇒ onChanged = null（真·置灰，不是"点了弹个提示"），
            // 而且整行 onTap 也一并摘掉：不给一条"看着能点"的路。
            trailing: Switch(
              key: switchKey,
              value: userOn,
              onChanged: serverOn ? flip : null,
            ),
            onTap: serverOn ? () => flip(!userOn) : null,
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  noteCopy,
                  key: noteKey,
                  style: const TextStyle(fontSize: 12, color: Colors.white54, height: 1.5),
                ),
                if (!serverOn)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Icon(Icons.lock_outline, size: 14, color: Colors.white38),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            serverOffCopy,
                            key: serverOffKey,
                            style: const TextStyle(
                                fontSize: 12, color: Colors.white38, height: 1.5),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
