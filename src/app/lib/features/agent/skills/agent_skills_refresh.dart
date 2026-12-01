/// 服务端技能目录（rank 150 下发层）的**唯一**拉取口（2026-12-01）。
///
/// 为什么要有这个文件：`AgentEngine.refreshSkills()` 自打写下来就**全仓零调用方**
/// （`agent_config.dart:328` 是它唯一的出现处），于是 `SkillProvider.mergeRemote()` 在生产里
/// 一次都没跑过 —— 模型每回合看见的目录永远是 APK 内置那几条（`builtin_skills.dart` 的
/// `kBuiltinSkills`，今天量到是 3 条），服务端 `/v1/agent/skills` 那条下发通道形同虚设。
/// `buildAgentEngine(skillSource:)` 只把**正文**取用器挂上了（`agent_config.dart:423`，
/// `load_skill` 命中才打网络），**目录**那一半从来没人拉 —— 这就是老板说的「能力为什么
/// 经常打包还会丢」里真丢的那一条。
///
/// 三条规矩，对应三种会真实发生的坏味道：
///  1. **幂等**：一个会话只真拉一次。拉成功之后 `ensureLoaded()` 直接返回，不再打网络 ——
///     用户连发十句话不该打十次目录；
///  2. **不重复注入**：合并走 `SkillProvider.mergeRemote()`，它按 rank 去重（服务端 150 压过
///     内置 100），重复调用是**替换**服务端那一层而不是往上叠 —— 所以「幂等」不等于「不许重试」，
///     失败可以再来，来了也不会叠出两份同名技能；
///  3. **离线不炸**：`RemoteSkillSource.fetchCatalog()` 自己把异常吞成空表（`remote_skill_source.dart:82`），
///     这里再包一层 `try/catch` + 超时兜底：拉不到就是拉不到，目录照旧给内置集，
///     并在 `SkillProvider.remoteReachable=false` 之下由目录自己写明「这是本机已有版本」。
///     网络再慢也不许把用户那一回合卡住 —— 只有**首回合**允许等它一小会儿（[firstTurnBudget]），
///     超时就把这一句话先答了，下一句之前目录照样会在后台补齐。
///
/// 第四件事（这条链欠的第二半）：目录文本以前在 `buildAgentEngine` 里被**冻结成字符串**
/// 递进 `AgentRunner`，所以"就算拉回来了模型也看不见"。那一半修在
/// `engine/agent_runner.dart` 的 `skillsCatalogProvider`（每步现取），本文件只负责把拉取动作
/// 挂到会回合上并让屏幕知道条数变了。
library;

import 'package:flutter/foundation.dart';

import '../agent_config.dart';
import 'remote_skill_source.dart';

/// 目录条数 / 可达性的**变更广播**（只读格靠它重读，不许让屏幕自己算）。
///
/// 为什么用 ValueNotifier 而不是 Riverpod 状态：写它的是智能体会话（纯 Dart 装配层），
/// 读它的是「我的」页那一格。让装配层去 import UI 侧的 provider 是反方向；一个进程内的
/// 计数通知器是这里最小的形状 —— 它不携带任何能力真值，只说"你再读一遍"。
final ValueNotifier<int> agentSkillsRevision = ValueNotifier<int>(0);

/// 一个会话一份的服务端技能目录拉取器。
class AgentSkillsRefresher {
  AgentSkillsRefresher({
    required this.engine,
    required this.source,
    this.firstTurnBudget = const Duration(milliseconds: 1200),
  });

  final AgentEngine engine;
  final RemoteSkillSource source;

  /// 首回合最多等它多久。超时不代表放弃：后台继续，下一回合之前目录就补齐了。
  ///
  /// 只有首回合等，是因为那一回合是模型**第一次**看见能力清单的地方 —— 早到一步，
  /// 服务端下发的技能这一句就用得上；而"用户说一句话被网络卡住"比"这一句先用内置目录"更糟。
  final Duration firstTurnBudget;

  bool _merged = false;
  Future<bool>? _inFlight;
  int _attempts = 0;
  Duration? _lastLatency;

  /// 是否已经成功合并过（成功之后不再打网络）。
  bool get merged => _merged;

  /// 打过几次目录（诊断读数：0 = 一次都没打；>1 = 前几次没成）。
  int get attempts => _attempts;

  /// 最近一次拉取的耗时（没拉过为 null）。真机上"能力丢了"到底是没拉、拉慢、还是拉崩，靠它分辨。
  Duration? get lastLatency => _lastLatency;

  /// 此刻进模型目录的条数（屏幕与判词都读这一个，别自己去数）。
  int get injectedCount => engine.skills.catalog.length;

  /// 确保目录拉过一次。返回"此刻是否已有服务端那一层"，**永不抛**。
  ///
  /// [wait] = 本回合愿意等它多久；传 null 表示不等（后台跑完算）。
  /// 封顶形态（`skillsEnabled=false`，板块小助手）压根不注入目录，于是**一次都不该打** ——
  /// 这里直接返回，白打一次网络是拿用户的流量换一个用不上的东西。
  Future<bool> ensureLoaded({Duration? wait}) async {
    if (!engine.config.skillsEnabled) return false;
    if (_merged) return true;
    _inFlight ??= _fetch().whenComplete(() => _inFlight = null);
    final running = _inFlight!;
    if (wait == null) return _merged;
    try {
      return await running.timeout(wait, onTimeout: () => _merged);
    } catch (_) {
      // 拉取内部的任何意外都不许冒到用户那一回合：目录是增强，不是这一句的前提。
      return _merged;
    }
  }

  Future<bool> _fetch() async {
    _attempts++;
    final before = engine.skills.catalog.length;
    final reachableBefore = engine.skills.remoteReachable;
    final startedAt = DateTime.now();
    var ok = false;
    try {
      // 走引擎那一个方法，不在这里复制一份合并逻辑：真值只有一份（agent_config.dart:328）。
      ok = await engine.refreshSkills(source);
    } catch (_) {
      ok = false;
    }
    _lastLatency = DateTime.now().difference(startedAt);
    if (ok) _merged = true;
    final after = engine.skills.catalog.length;
    // 只有**读数真的变了**才惊动屏幕：没变就重绘一次，是在教后来的人"这个通知可以随便发"。
    if (after != before || reachableBefore != engine.skills.remoteReachable) {
      agentSkillsRevision.value++;
    }
    return ok;
  }
}
