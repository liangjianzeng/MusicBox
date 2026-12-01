/// 「我的」页里的**能力自检格**（2026-12-01，只读，不改任何开关）。
///
/// 老板的原话：「打包的版本太乱了，智能体、复刻的能力为什么经常打包还会经常丢」。
/// 今天量过的三件事共同决定了这一格必须存在、且**一个字都不许写死**：
///  ① 装错包（15:02 别人那颗 sha=2174da99… 躺在共用产物路径上被我们当自己人）；
///  ② 装旧包（比 HEAD 旧 40 分钟的 apk 装上了机，文件名对、内容不对，versionCode 恒 1 ⇒
///     MIUI 把同版本 `-r` 静默跳过，adb 照样回 Success）；
///  ③ **真丢**（`refreshSkills()` 全仓无调用方 ⇒ 模型永远只见 APK 内置那几条技能；
///     以及那条假开关：`webSearchOn` 端上一个字节都没读）。
/// 前两条的答案是"这颗包到底是哪一颗"（构建号那一格已经答了），这一格答的是**第三条**：
/// 这颗包里到底带没带这些能力、带了多少。
///
/// ── 三条纪律，每条都是今天栽过的跟头 ─────────────────────────────────────────
///  1. **不许有硬编码清单**。这一格里出现的每一个能力名、档位名、开关位，都是从**装配现场**
///     现读的：工具名取自 `tools/*.dart` 的常量（不是这里抄的一份字符串）、条数取自
///     `AgentToolRegistry.visible()` 与 `SkillProvider.catalog`、档位取自 `CreationTiers.all`、
///     服务端那半边取自 `RemoteConfig.featureState()`。写死一份清单 = 再造一个会说谎的展示位，
///     今天那条假开关就是这么长出来的（屏幕上写着有，端上一个字节都没读）。
///  2. **「没拿到」不等于「关」**。服务端那三项各是三种态：开 / 关（运营位关着）/ 没拿到
///     （配置没回来，装配侧是**没依据所以 fail-closed**）。今天这两种被混为一谈过，
///     于是屏幕上那句"没开"同时替两种完全不同的故障背了锅。
///  3. **只读**。这里没有任何 setState 之外的写：不改偏好、不改开关、不导航。
///     唯一的开关在上面的「端侧搜索」那一格（判据也只在那一条线上）。
///     本格的文案零钱字、零配额暗示（判词逐字扫屏上渲染出来的那几行，
///     见 `test/capability_selfcheck_test.dart` 判词⑤）。
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/state.dart';
import '../agent/agent_bootstrap.dart';
import '../agent/agent_web_search.dart';
import '../agent/skills/agent_skill.dart';
import '../agent/skills/agent_skills_refresh.dart';
import '../agent/tools/ask_tools.dart';
import '../agent/tools/knowledge_web_search_tool.dart';
import '../agent/tools/proposal_tools.dart';
import '../agent/ui/agent_view_model.dart';
import '../create/shell_replica.dart';
import '../creation/tier_config.dart';
import 'build_number.dart';

// ── 状态字（三种态各说各的真相，同义重复等于没说）────────────────────────────

/// 一颗能力在这包里的三种存在形态。**没带**与**说不清**必须分开：
/// 前者是"这颗包确实没编进去"，后者是"我没读到依据"—— 后者不许被渲染成前者。
enum CapabilityPresence { present, absent, unknown }

/// 服务端运营位的三态。`notFetched` 与 `off` 是两件事，见上面纪律②。
enum ServerFlagState { on, off, notFetched }

const String kCapabilityStatePresent = '带';
const String kCapabilityStateAbsent = '没带';
const String kCapabilityStateUnknown = '说不清';
const String kCapabilityToolOn = '在';
const String kCapabilityToolOff = '不在';
const String kCapabilityServerOn = '开';
const String kCapabilityServerOff = '关（后台运营位关着）';
const String kCapabilityServerMissing = '没拿到（配置没回来，装配按关处理）';

const String kCapabilityCardTitle = '能力自检（只读）';
const String kCapabilityCardNote = '下面每一项都是从这颗包的装配现场现读的，不是写在这里的清单：'
    '要判断"这颗包到底带没带这些能力"，看这一格，别看代码注释。'
    '要改开关请到上面「$kAgentWebSearchSwitchTitle」那一格，这里一个字都不改。';

/// 服务端那三个位的**键名来源**（都是各自那条线上的常量，本格不抄字面串）。
/// 装配侧读它们的入口分别是 `tier_config.dart` 的 `cocreateEnabledOf` / `replicaEnabledOf`
/// 与 `agent_web_search.dart` 的 `agentWebSearchServerOn`，本格只把结果**如实念出来**。
class CapabilityFlagKey {
  const CapabilityFlagKey({required this.key, required this.what});

  /// 服务端 `features` 里的键（真值来自那条线的常量）。
  final String key;

  /// 这一位管的是什么（说人话，避免屏幕上只剩一个英文键名）。
  final String what;
}

List<CapabilityFlagKey> capabilityFlagKeys() => [
      // 「智能体」这三个字是界面用语（屏幕上要说人话，不能只剩一个英文键名）；
      // **键**仍旧取自 `CreationTiers.cocreateFlag`，本格不自带任何能力数据。
      const CapabilityFlagKey(
        key: CreationTiers.cocreateFlag,
        what: '智能体档位是否放给这个用户',
      ),
      CapabilityFlagKey(
        key: CreationTiers.replicaFlag,
        // 档位名取自注册表本身（`CreationTiers.all` 里那一档的 label），不在这里抄。
        what: '${CreationTiers.labelOf(CreationTiers.tierReplica)}档位是否放给这个用户',
      ),
      const CapabilityFlagKey(
        key: kAgentWebSearchFlag,
        what: '$kAgentWebSearchSwitchTitle那条出网通道',
      ),
    ];

/// 本格必须点名的三把工具（名字一律取自各工具文件里的常量，**不在这里抄字面串**）。
/// 它们分别是「出网检索 / 问用户 / 出歌的确认票」三条路的把手 —— 少任何一把，
/// 那条路在屏幕上看起来都还在，点下去却什么都不会发生（真机上就这个形状）。
List<String> capabilityRequiredTools() => const [
      kWebSearchToolName,
      kAskUserToolName,
      kProposeGenerateToolName,
    ];

/// 一格的全部读数。全部由 [collectCapabilityInventory] 从装配现场算出来。
@immutable
class CapabilityInventory {
  const CapabilityInventory({
    required this.identity,
    required this.agentTier,
    required this.agentTierWhy,
    required this.replicaTier,
    required this.replicaTierWhy,
    required this.toolNames,
    required this.registeredToolCount,
    required this.skillCountInjected,
    required this.skillCountBuiltin,
    required this.skillCountServer,
    required this.skillsRemoteReachable,
    required this.skillsCatalogEnabled,
    required this.serverFlags,
  });

  /// 构建身份：与「构建号」那一格**同一份真值**（`build_number.dart` 的 `readBuildIdentity`），
  /// 本格刻意不另取一遍 PackageManager，也不自己拼字符串。
  final BuildIdentity identity;

  final CapabilityPresence agentTier;

  /// 判定依据（一句话）。不许只给结论不给依据 —— 屏幕上那一行要能自证。
  final String agentTierWhy;

  final CapabilityPresence replicaTier;
  final String replicaTierWhy;

  /// 模型**此刻**看得见的工具名（`AgentToolRegistry.visible()`，即发进 schema 的那一份）。
  final List<String> toolNames;

  /// 注册表在册总数（含被可见性过滤掉的那些）—— 与上一条不等时说明有工具被摘了。
  final int registeredToolCount;

  /// **真正注入给模型的技能目录条数**（"能力真丢"的那条就体现在这个数字上）。
  /// 它是 `SkillProvider.catalog` 的长度，也就是 `<available_skills>` 里那几行；
  /// 刻意**不显示"应该有 5 个"** —— 这一格只报实际数，理想值归期望表管。
  final int skillCountInjected;
  final int skillCountBuiltin;
  final int skillCountServer;

  /// 服务端下发此刻是否可达（false = 目录里那句「这是本机已有版本」正在生效）。
  final bool skillsRemoteReachable;

  /// 这个会话是否注入技能目录（封顶形态 = false，于是上面那个数天然是 0，不是掉了）。
  final bool skillsCatalogEnabled;

  /// 键 = 服务端 `features` 里的键；值 = 三态。
  final Map<String, ServerFlagState> serverFlags;

  bool toolPresent(String name) => toolNames.contains(name);

  /// 技能那一行的读数（如实：0 就说 0，并说清是"没注入目录"还是"下发没取到"）。
  String get skillsLine {
    if (!skillsCatalogEnabled) return '$kCapabilityStateAbsent（这个会话根本不注入技能目录）';
    final tail = skillsRemoteReachable
        ? '内置 $skillCountBuiltin · 服务端下发 $skillCountServer'
        : '只有本机自带的 $skillCountBuiltin（服务端那份此刻没取到）';
    return '进模型 $skillCountInjected 条 · $tail';
  }

  static String presenceCopy(CapabilityPresence p, String why) => switch (p) {
        CapabilityPresence.present => '$kCapabilityStatePresent（$why）',
        CapabilityPresence.absent => '$kCapabilityStateAbsent（$why）',
        CapabilityPresence.unknown => '$kCapabilityStateUnknown（$why）',
      };

  static String serverCopy(ServerFlagState s) => switch (s) {
        ServerFlagState.on => kCapabilityServerOn,
        ServerFlagState.off => kCapabilityServerOff,
        ServerFlagState.notFetched => kCapabilityServerMissing,
      };
}

/// **唯一取数处**：从装配现场把这一格要念的东西全读出来。
///
/// 单独成函数（而不是埋在 widget 里）是为了判词能直接钉它：widget 测的是"屏幕上真渲染出来了"，
/// 这个函数测的是"渲染出来的那几个数确实是装配现场的值"。两处读的是同一个函数，
/// 所以不存在"测试绿的、屏幕是另一套"。
CapabilityInventory collectCapabilityInventory({
  required WidgetRef ref,
  required BuildIdentity identity,
}) {
  // ── 智能体档：真值 = 会话到底装配起来了没有（`agent_bootstrap.dart` 的 `buildCocreateSession`
  //    由 `main.dart` 的 `agentSessionProvider.overrideWith` 递进来）。
  //    没接线时那个 provider 的默认实现会**抛**（`ui/agent_view_model.dart` 的 UnimplementedError），
  //    抛 = "这条线没接上"，是一种读数，不是异常：这里必须吃得下并如实说"没带"。
  AgentBridgeSession? bridge;
  String agentWhy;
  try {
    final s = ref.watch(agentSessionProvider);
    if (s is AgentBridgeSession) {
      bridge = s;
      agentWhy = '会话已装配，引擎在册 ${s.engine.registry.all.length} 把工具';
    } else {
      agentWhy = '会话类型不是本线那一个（${s.runtimeType}）';
    }
  } catch (e) {
    agentWhy = '装配未接线：$e';
  }

  // ── 复刻档：真值 = `CreationTiers.all` 里那一档在不在 + 创建页 switch 认的那个 shell
  //    widget（`features/create/shell_replica.dart` 的 `ShellReplica`）在不在这颗包里。
  //    档位表只有一份（`tier_config.dart`），本格**不复制**一份档位清单。
  final replicaSpec = CreationTiers.byTier(CreationTiers.tierReplica);
  CapabilityPresence replicaPresence;
  String replicaWhy;
  if (replicaSpec == null) {
    replicaPresence = CapabilityPresence.absent;
    replicaWhy = '档位表里没有 tier=${CreationTiers.tierReplica} 这一档';
  } else if (replicaSpec.flagKey != CreationTiers.replicaFlag) {
    replicaPresence = CapabilityPresence.absent;
    replicaWhy = '档位在册，但灰度位不是 ${CreationTiers.replicaFlag}（写的是 ${replicaSpec.flagKey}）';
  } else {
    // 构造得出来 = 这个 shell 类型编进了这颗包（`create_page.dart` 的
    // `CreationTiers.tierReplica => ShellReplica(...)` 认的就是它）。
    final entry = replicaShellEntry();
    if (entry == null) {
      replicaPresence = CapabilityPresence.absent;
      replicaWhy = '档位在册，但入口 widget 构造不出来（复刻档没编进来）';
    } else {
      replicaPresence = CapabilityPresence.present;
      replicaWhy = '档位在册，入口 ${entry.runtimeType} 可构造';
    }
  }

  // ── 工具与技能：一律取引擎注册表 / 技能装载器的**实况**，不抄清单。
  final visible = bridge?.engine.registry.visible().map((t) => t.name).toList() ?? const <String>[];
  final registered = bridge?.engine.registry.all.length ?? 0;
  final skills = bridge?.engine.skills;
  final catalogEnabled = bridge?.engine.config.skillsEnabled ?? false;
  var builtin = 0;
  var server = 0;
  var injected = 0;
  var reachable = false;
  if (skills != null) {
    injected = catalogEnabled ? skills.catalog.length : 0;
    builtin = skills.skills.where((s) => s.source == AgentSkillSource.builtin).length;
    server = skills.skills.where((s) => s.source == AgentSkillSource.server).length;
    reachable = skills.remoteReachable;
  }

  // ── 服务端那半边：三态，**没拿到不许渲染成关**（见文件头纪律②）。
  final rc = ref.read(remoteConfigProvider);
  final flags = <String, ServerFlagState>{};
  for (final k in capabilityFlagKeys()) {
    final raw = rc?.featureState(k.key);
    flags[k.key] = raw == null
        ? ServerFlagState.notFetched
        : (raw ? ServerFlagState.on : ServerFlagState.off);
  }

  return CapabilityInventory(
    identity: identity,
    agentTier: bridge == null ? CapabilityPresence.absent : CapabilityPresence.present,
    agentTierWhy: agentWhy,
    replicaTier: replicaPresence,
    replicaTierWhy: replicaWhy,
    toolNames: List.unmodifiable(visible),
    registeredToolCount: registered,
    skillCountInjected: injected,
    skillCountBuiltin: builtin,
    skillCountServer: server,
    skillsRemoteReachable: reachable,
    skillsCatalogEnabled: catalogEnabled,
    serverFlags: flags,
  );
}

/// 复刻档入口真值：创建页 switch 认的就是这个类型。
///
/// 刻意**引** `features/create/shell_replica.dart` 里那个类，而不是在本格抄一份"复刻档应该长什么样"：
/// 那条线要是把文件从编译里摘掉，这一行当场编译不过（机检
/// `scripts/verify_capability_manifest.mjs` 按同一处对账）。
/// 「档位在册、但创建页不再路由到它」这一种 runtime 读不出来，由机检那条静态对账兜住。
Widget? replicaShellEntry() {
  if (CreationTiers.byTier(CreationTiers.tierReplica) == null) return null;
  return const ShellReplica();
}

/// 「我的」页那一格。位置：紧挨「端侧搜索」与「构建号」那两格的下面（不动「服务器地址」）。
class CapabilitySelfCheckCard extends ConsumerStatefulWidget {
  const CapabilitySelfCheckCard({super.key, this.channel});

  /// 测试注入用；真机走 `build_number.dart` 里那个默认通道。
  final MethodChannel? channel;

  static const Key cardKey = Key('me-capability-card');
  static const Key buildKey = Key('me-capability-build');
  static const Key agentTierKey = Key('me-capability-agent-tier');
  static const Key replicaTierKey = Key('me-capability-replica-tier');
  static const Key toolsKey = Key('me-capability-tools');
  static const Key skillsKey = Key('me-capability-skills');
  static const Key noteKey = Key('me-capability-note');

  /// 某一把必需工具的那一行（键名里的名字由常量算出来，判词也按同一函数定位）。
  static Key toolKey(String toolName) =>
      Key('me-capability-tool-${toolName.replaceAll('.', '_')}');

  /// 服务端某一位的那一行（同上：键名由服务端键算出来，本格不抄字面串）。
  static Key serverKey(String flagKey) =>
      Key('me-capability-server-${flagKey.replaceAll('.', '_')}');

  @override
  ConsumerState<CapabilitySelfCheckCard> createState() => _CapabilitySelfCheckCardState();
}

class _CapabilitySelfCheckCardState extends ConsumerState<CapabilitySelfCheckCard> {
  /// 与「构建号」那一格同源：取不到就老实是 `unknown-*`，不许留白、更不许崩。
  BuildIdentity _identity = BuildIdentity.unknown;

  @override
  void initState() {
    super.initState();
    readBuildIdentity(channel: widget.channel).then((id) {
      if (mounted) setState(() => _identity = id);
    });
    // 目录条数变了（服务端那一层合并进来 / 或者发现取不到）⇒ 重读一次真值。
    // 这不是"屏幕自己算能力"：通知器只说"再读一遍"，读数仍旧走 collectCapabilityInventory。
    agentSkillsRevision.addListener(_onSkillsChanged);
  }

  void _onSkillsChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    agentSkillsRevision.removeListener(_onSkillsChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final inv = collectCapabilityInventory(ref: ref, identity: _identity);
    return Card(
      key: CapabilitySelfCheckCard.cardKey,
      margin: EdgeInsets.zero,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ListTile(
            dense: true,
            visualDensity: const VisualDensity(vertical: -2),
            contentPadding: const EdgeInsets.symmetric(horizontal: 4),
            leading: const Icon(Icons.verified_outlined, size: 16),
            title: const Text(kCapabilityCardTitle,
                style: TextStyle(fontSize: 11, color: Colors.white38)),
            subtitle: Text(
              inv.identity.label,
              key: CapabilitySelfCheckCard.buildKey,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                fontFamily: 'monospace',
                color: inv.identity.isUnknownVersion ? Colors.white30 : Colors.white54,
              ),
            ),
          ),
          _row('智能体档', CapabilityInventory.presenceCopy(inv.agentTier, inv.agentTierWhy),
              CapabilitySelfCheckCard.agentTierKey),
          _row('复刻档', CapabilityInventory.presenceCopy(inv.replicaTier, inv.replicaTierWhy),
              CapabilitySelfCheckCard.replicaTierKey),
          _row(
            '已注册工具',
            inv.registeredToolCount == inv.toolNames.length
                ? '${inv.toolNames.length} 把（模型可见）'
                : '${inv.toolNames.length} 把可见 · 在册 ${inv.registeredToolCount} 把',
            CapabilitySelfCheckCard.toolsKey,
          ),
          // 三把必需的把手各占一行：少哪一把，屏幕上就该看见哪一行写着"不在"，
          // 而不是等用户点下去才发现那条路是空的。
          for (final t in capabilityRequiredTools())
            _row(
              _toolLabel(t),
              inv.toolPresent(t) ? kCapabilityToolOn : kCapabilityToolOff,
              CapabilitySelfCheckCard.toolKey(t),
            ),
          _row('技能目录', inv.skillsLine, CapabilitySelfCheckCard.skillsKey),
          const Divider(height: 16, thickness: 0.5, color: Colors.white12),
          for (final k in capabilityFlagKeys())
            _row(
              '${k.key} · ${k.what}',
              CapabilityInventory.serverCopy(inv.serverFlags[k.key] ?? ServerFlagState.notFetched),
              CapabilitySelfCheckCard.serverKey(k.key),
            ),
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 4, 16, 14),
            child: Text(
              kCapabilityCardNote,
              key: CapabilitySelfCheckCard.noteKey,
              style: TextStyle(fontSize: 11, color: Colors.white30, height: 1.5),
            ),
          ),
        ],
      ),
    );
  }

  /// 工具行的标题：必需工具一律用**它自己的名字**（常量原值）。
  /// 「$kAgentWebSearchSwitchTitle」那一把额外带上用户在别处见过的那个中文叫法，
  /// 让屏幕上这一行和上面那格说的是同一件事（名字的真源仍旧在 `agent_web_search.dart`）。
  String _toolLabel(String toolName) =>
      toolName == kWebSearchToolName ? '$kAgentWebSearchSwitchTitle（$toolName）' : toolName;

  Widget _row(String title, String value, Key key) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 2, 16, 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 132,
            child: Text(title,
                style: const TextStyle(fontSize: 11, color: Colors.white38)),
          ),
          Expanded(
            child: Text(
              value,
              key: key,
              style: const TextStyle(fontSize: 11, color: Colors.white70, height: 1.4),
            ),
          ),
        ],
      ),
    );
  }
}
