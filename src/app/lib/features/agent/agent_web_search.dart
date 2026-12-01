/// 端侧联网检索（智能体那条 `knowledge.web_search` 通道）的**授权判据 + 偏好层**。
///
/// 为什么单独一个文件、而且判据只写在这一处：这条通道是端侧唯一会"把用户说的话原样
/// 发给服务器、由服务器去外面检索"的能力。老板报的缺陷正是它的把手缺失 ——
/// 「tongyilite 的智能体和端侧搜索能力借鉴，移植的时候居然少了端侧搜索的端侧配置开关和设置。
/// 我的里根本没有，用户怎么控制端侧搜索」。补一个把手容易，难的是**别再长出第二个判据**：
/// 一旦 UI 判一遍、装配判一遍、网关再判一遍，就必然出现「屏幕上说没开、工具其实挂着」
/// 那种比没有开关更糟的假开关（本次的成因正是端上一处都没判）。
///
/// 唯一判据（两个条件取与，缺一个就是关）：
///   **用户开关**（本机偏好 `agent_web_search_enabled`，**无记录 = 关**）
///   ∧ **服务端运营位**（`GET /v1/app/config` 的 `features.agentWebSearch`，
///     服务端种子 `on=0, gray=0` = 缺省关；配置没下来同样按关处理）
/// 两个缺省都是关，方向一致：出网能力 fail-closed，不许端上默认开。
///
/// 三条读取路径**都回到这同一个判据**，只是取数入口不同：
///  · 「我的」页那颗开关 → provider（[agentWebSearchPrefProvider] / [agentWebSearchAllowedProvider]）；
///  · 装配与会话（只有 [ApiClient]、没有 `Ref`）→ [AgentWebSearchAccess.ofApi]；
///  · 复刻线（`features/create/shell_replica.dart` 那颗「联网搜索」钮，**不归本文件改**）
///    → 直接调 [agentWebSearchAllowed]，不要在它自己那边复制判定。
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/api_client.dart';
import '../../core/config.dart';
import '../../core/state.dart';

/// 服务端运营位的键名（`GET /v1/app/config` 响应体 `features` 里那一项）。
///
/// 与服务端 `src/server/core/appconfig.js` 的 `FLAG_KEYS` 同名同义；真拦在
/// `src/server/api/agent.js` 的 `POST /v1/agent/tools/web_search`（关着直接 `NOT_FOUND`）。
/// 端侧这份只决定**挂不挂工具、开关给不给拧**，不当第二道鉴权用 —— 围栏在服务端。
const String kAgentWebSearchFlag = 'agentWebSearch';

// ── 用户可见文案（**唯一真源住在这里**，2026-11-30 老大拍板）────────────────
//
// 为什么文案住在 agent 侧而不是「我的」那个 UI 文件里：这条通道的名字要出现在三个地方 ——
// 智能体装配、「我的 → 端侧搜索」那一格、复刻档那颗「联网搜索」钮旁边的指引。真源住在
// 其中任何一个界面文件里，另外两处就得跨目录去 import 别人的界面（`features/create/` 依赖
// `features/me/` 就是那种不该出现的方向）。文案与判据同处一文件，也顺手保证了
// "名字说的"与"判据管的"是同一件事。
//
// 红线：这些字面串里**一个字都不许出现钱/账本类字样，也不许暗示"能用几次"**
// （判词⑤ 逐字扫屏上渲染出来的那几行，见 `test/agent_web_search_toggle_test.dart`）。

/// 「我的」页那一格的用户可见名 —— 别处要指引用户去开，就引这一个常量。
const String kAgentWebSearchSwitchTitle = '端侧搜索';

/// 只读取证说明：这条通道到底把什么发出去、发给谁。开关旁边必须写这个 ——
/// 不给看内容的同意不算同意（架构红线：App 从不直连外部引擎）。
const String kAgentWebSearchNoteCopy = '打开后，我们只会把要查的关键词（比如歌名、风格词）原样'
    '发给我们的服务器，由服务器去检索，再把整理好的资料交给助手；'
    'App 从不直接连接外部搜索引擎。';

/// 服务端把运营位关着时说的那句实话。不许写"已开启"，也不许写成"稍后再试"：
/// 它现在就是打不开，得由后台开（真值口径：没有依据说能，就照实说不能）。
const String kAgentWebSearchServerOffCopy = '这条通道目前由后台统一关闭，暂时打不开。';

/// 这一步上屏的那句人话（2026-12-01 D2 定案：**一条通道一个字符串，单一真源**）。
///
/// 为什么这句话必须住在这里、而且只住一处：它过去被写了两遍 —— 工具本体
/// （`tools/knowledge_web_search_tool.dart` 的 `activityLabel`）一句，界面那张兜底
/// 对照表（`ui/agent_view_model.dart` 的 `agentHumanToolLabel`）另一句。真机
/// （小米13 `98fc9410`，`tmp/evidence/mi13-latch/G06_steps_crop.png`）上走真工具调用时，
/// 链路是 `agent_runner.dart` 把 `tool.activityLabel` 交给 `AgentToolStarted.userLabel`
/// → `agent_bootstrap.dart` 原样填进 `AgentToolCall.label` → `agent_view_model.dart`
/// 「label 非空优先」，于是**对照表里那句对真工具调用根本到不了屏幕**：屏幕念「我去查了一下
/// 资料」，代码里却写着「我去查了一下外面的说法」。一个展示位两套话，就是"会说谎的展示位"
/// 的形状 —— 读代码的人以为屏幕上会出现后者，而它永远不出现。
///
/// 现在两条通道（工具自带的、兜底对照表的）都引用这一个常量：改这句话只有这一处可改，
/// 也不许在这里长出第三种措辞。语义仍是"查了一下资料"这一档（不承诺查到了什么）。
const String kWebSearchActivityLabel = '我去查了一下资料';

/// 三个状态字（刻意各不相同，同义重复等于没说）。
const String kAgentWebSearchStateOn = '已打开';
const String kAgentWebSearchStateOff = '未打开';

/// 用户这边是开的、但后台那条闸还关着 —— 必须说"未生效"，不许念成"已开启"。
const String kAgentWebSearchStateInert = '未生效';

/// 状态字的唯一取法（屏幕不许自己判：判据与装配用的是同一条规则的两个读数）。
String agentWebSearchStateCopy({required bool allowed, required bool serverOn}) {
  if (allowed) return kAgentWebSearchStateOn;
  return serverOn ? kAgentWebSearchStateOff : kAgentWebSearchStateInert;
}

/// **唯一判据**：用户开关 ∧ 服务端运营位。
///
/// 判据写成纯函数就是为了能被判词直接钉住（不依赖 Flutter、不依赖网络）：
/// 用户开、服务端关 ⇒ 关；用户关、服务端开 ⇒ 也关。
bool agentWebSearchAllowed({required bool userOn, required bool serverOn}) =>
    userOn && serverOn;

/// 服务端那半边。`null`（配置还没下来 / 拉取失败）按**关**处理：
/// 与 `features/creation/tier_config.dart` 对 `createAgentMode` 的 fail-closed 同一口径 ——
/// 没有依据说"能"，就不许按"能"装配（那次拍桌子的原罪就是拿缺省冒充依据）。
bool agentWebSearchServerOn(RemoteConfig? rc) =>
    rc?.featureOn(kAgentWebSearchFlag) ?? false;

/// 装配层用的服务端那半边（那条路上只有 [ApiClient]，拿不到 `remoteConfigProvider`）。
///
/// 取的是 `ApiClient` 留的**最后一份** `/v1/app/config` 原样读数，判据仍是
/// [agentWebSearchServerOn] —— 同一条规则，两个取数入口，不是第二个真源。
bool agentWebSearchServerOnOfApi(ApiClient api) {
  final raw = api.lastAppConfig;
  return agentWebSearchServerOn(raw == null ? null : RemoteConfig(raw));
}

/// 用户那半边（本机偏好）。**无记录 = false**，见 `core/config.dart` 的
/// `Prefs.agentWebSearchEnabled`。
bool agentWebSearchUserOn(Prefs prefs) => prefs.agentWebSearchEnabled;

/// 活读闸：装配时只拿一次它，**每次真要用的时候现取**。
///
/// 为什么必须活读而不是快照：会话是启动时装配一次的（`main.dart` 里 override `agentSessionProvider`），
/// 而 `/v1/app/config` 可能在装配之后才回来、用户也可能在「我的」里刚把开关拧掉。
/// 快照会把这两种情况都变成"屏幕上写着关、工具还挂着"——那正是本次缺陷的形状。
class AgentWebSearchAccess {
  const AgentWebSearchAccess({required this.userOn, required this.serverOn});

  /// 用户开关的取数口（活读）。
  final bool Function() userOn;

  /// 服务端运营位的取数口（活读）。
  final bool Function() serverOn;

  bool get userEnabled => userOn();
  bool get serverEnabled => serverOn();

  /// 此刻到底许不许联网检索。每次都现取，不复用上一次的结果。
  bool get allowed =>
      agentWebSearchAllowed(userOn: userOn(), serverOn: serverOn());

  /// 线上用的那一个：从 `ApiClient` 身上的两处既有读数现取（不新增网络请求）。
  static AgentWebSearchAccess ofApi(ApiClient api) => AgentWebSearchAccess(
        userOn: () => agentWebSearchUserOn(api.prefs),
        serverOn: () => agentWebSearchServerOnOfApi(api),
      );

  /// 恒关：没有授权出口时的缺省（测试、以及任何"没接线"的场景）。
  ///
  /// 刻意提供它，是为了让"忘了接"落到关的那一侧，而不是落到 `null` 再由别人
  /// 顺手 `?? true` 兜一个开（出网能力不许有这种兜底）。
  static const AgentWebSearchAccess denied =
      AgentWebSearchAccess(userOn: _never, serverOn: _never);
}

bool _never() => false;

// ── Riverpod 层：给「我的」页那颗开关用 ─────────────────────────────────────
//
// 判据不在这里再写一遍：三个 provider 只是把上面那三个纯函数接到状态上。

/// 用户开关的状态与**唯一写入口**（写它 = 同时落 SharedPreferences，重启后保持）。
class AgentWebSearchPrefNotifier extends StateNotifier<bool> {
  AgentWebSearchPrefNotifier(this._prefs) : super(_prefs.agentWebSearchEnabled);

  final Prefs _prefs;

  /// 拧开关。落盘在改状态**之前**：状态是给屏幕看的，盘上是重启后唯一能恢复的东西，
  /// 顺序反了会出现"屏幕上已开、重启又回到关"。
  /// 服务端关着时界面根本不给拧（那颗开关是灰的），所以这里不重复判服务端 ——
  /// 判了就是第二个判据点。
  Future<void> setEnabled(bool v) async {
    if (state == v) return; // 幂等：不重复落盘，也不惊动任何依赖方
    await _prefs.setAgentWebSearchEnabled(v);
    state = v;
  }
}

/// 用户开关（本机偏好）。缺省 false。
final agentWebSearchPrefProvider =
    StateNotifierProvider<AgentWebSearchPrefNotifier, bool>(
        (ref) => AgentWebSearchPrefNotifier(ref.watch(prefsProvider)));

/// 服务端运营位（布尔化）。刻意是 `bool`：值没翻就不通知依赖方，
/// 免得每次 `/v1/app/config` 刷新都把智能体会话重建一遍。
final agentWebSearchServerFlagProvider = Provider<bool>(
    (ref) => agentWebSearchServerOn(ref.watch(remoteConfigProvider)));

/// 此刻是否真的允许联网检索（屏幕与装配共用这一个数）。
final agentWebSearchAllowedProvider = Provider<bool>(
  (ref) => agentWebSearchAllowed(
    userOn: ref.watch(agentWebSearchPrefProvider),
    serverOn: ref.watch(agentWebSearchServerFlagProvider),
  ),
);
