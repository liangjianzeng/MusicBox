import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 在线状态的**真源**：以真实流量与常驻 WSS 为准，而不是只看启动那一刻。
///
/// 为什么要单独一个源：`SessionState.netOnline` 只在启动连网失败时才置 false，
/// 于是「服务器中途死了」屏上什么都不提示（用户点生成才莫名失败），
/// 而「启动时连不上、后来通了」又会一路挂着红条 —— 两头都在误导。
/// 这里把判定挂到**每一次真实请求**与 **WSS 状态**上：通了就算在线，连不上才离线。
class ConnectivityNotifier extends StateNotifier<bool> {
  ConnectivityNotifier() : super(true);

  Timer? _grace;

  // ── 自愈（2026-12-01 小米13 真机：服务端明明活着，屏上却一路「此刻连不上」）──────
  //
  // `markOnline` 只有一个入口：**有人发了一次真请求并且成功了**。平时这话成立 —— 用户一直在点，
  // 总有真流量。但"已经判离线"那一刻恰恰相反：智能体页的发送被离线闸挡在门外（挡住是对的，
  // 断头发出去只会白转圈），首页也没人轮询 —— 于是"有人发一次真请求"这件事**永远等不到**，
  // 判据被自己的闸门锁死。真机现场：宿主机 `ss -tn` 里那条连接还在 ESTAB、`/healthz` 还是 ok，
  // 屏上却一路挂着「连不上服务器，智能体这会儿干不了活」，用户只能杀进程。
  // 那不是诚实，那是把**一次**真实的失败永久化。
  //
  // 补的只有一件事：**判据为离线期间，隔一会儿自己去问一句真源**（一次真请求）。三条不许：
  //  ① 探针**不许自己宣布在线** —— 它只负责"发一发"，翻状态仍然只有 onResponse 那条唯一真源；
  //  ② 服务端真死着的时候探针次次不通 ⇒ 判据必须一路离线（"问了三次没人答"不等于"通了"）；
  //  ③ 探针只在离线时跑，一翻回在线立刻摘表 —— 不许拿常驻轮询换"看得见"（与 job 看门狗同调）。
  /// 探针本体：一次**真实**请求，由装配层接到 `ApiClient` 上（见 `state.dart` 的
  /// `apiClientProvider`）。这里不问成功失败、也不下任何结论 —— 成功会经由既有拦截器
  /// 回到 [markOnline]。**null = 没接线**（测试容器 / 装配没起来）⇒ 不自愈，与今天一致。
  Future<void> Function()? probe;

  /// 离线期间的探询间隔（只在离线时跑）。
  Duration healEvery = const Duration(seconds: 4);

  /// 连续离线最多探多久：问满就停手省电，用户的下一次动作（发言 / 点重试）会重开一轮。
  Duration healWindow = const Duration(minutes: 5);

  Timer? _heal;
  DateTime? _healDeadline;
  Completer<void>? _probeFlight;
  DateTime? _lastProbeAt;

  /// 这条自愈通道此刻挂没挂着（接线自检与测试读它 —— "修好了却没人调用"那一类缺陷的收尾判词）。
  bool get healArmed => _heal != null;

  /// 一次真实成功请求 / WSS 连上 → 立刻判在线（横幅当场消失）
  void markOnline() {
    _grace?.cancel();
    _grace = null;
    _stopHeal(); // 有人发出去并且通了 ⇒ 不必再自己问
    if (!state) state = true;
  }

  /// 连接类失败 → 宽限一会儿再判离线，避免网络瞬断闪一下横幅。
  /// [grace] 由调用方按信号强弱给：请求失败给短的，WSS 掉线给长的（它会自己重连）。
  void markOffline({Duration grace = const Duration(seconds: 3)}) {
    if (_grace?.isActive ?? false) return;
    _grace = Timer(grace, () {
      if (mounted) _setOffline();
    });
  }

  /// 强制立即离线（测试/明确断网用），不等宽限
  void markOfflineNow() {
    _grace?.cancel();
    _grace = null;
    if (mounted) _setOffline();
  }

  void _setOffline() {
    state = false;
    _armHeal();
  }

  /// 立刻问一句真源：用户在屏幕上动了（发言 / 点重试）= 他在等下文，不该让他等下一个定时器。
  ///
  /// 单飞 + 节流：连点不许把服务端打出一发探针风暴；节流窗内的后来者直接并到在飞的那一发上。
  /// 探针本身**什么都不宣布** —— 它通没通，由拦截器经 [markOnline] / [markOffline] 说。
  Future<void> probeNow({Duration minGap = const Duration(milliseconds: 800)}) async {
    _armHeal(); // 用户还张开着手 ⇒ 停掉的窗口重开一轮
    final flight = _probeFlight;
    if (flight != null) return flight.future;
    final p = probe;
    if (p == null) return;
    final last = _lastProbeAt;
    if (last != null && DateTime.now().difference(last) < minGap) return;
    final c = Completer<void>();
    _probeFlight = c;
    _lastProbeAt = DateTime.now();
    try {
      await p();
    } catch (_) {
      // 不通就什么都不说：判据归拦截器，这里只负责"去问了一句"。
    } finally {
      _probeFlight = null;
      c.complete();
    }
  }

  void _armHeal() {
    if (state || probe == null) return; // 在线不探；没接线也不装样子
    final now = DateTime.now();
    final deadline = _healDeadline;
    if (deadline == null || !now.isBefore(deadline)) _healDeadline = now.add(healWindow);
    if (_heal != null) return;
    _heal = Timer.periodic(healEvery, (_) {
      if (state) {
        _stopHeal();
        return;
      }
      final d = _healDeadline;
      if (d == null || !DateTime.now().isBefore(d)) {
        _stopHeal(); // 问满停手：不改变任何事实的重复敲，敲它做什么
        return;
      }
      probeNow();
    });
  }

  void _stopHeal() {
    _heal?.cancel();
    _heal = null;
    _healDeadline = null;
  }

  @override
  void dispose() {
    _grace?.cancel();
    _stopHeal();
    super.dispose();
  }
}

final connectivityProvider =
    StateNotifierProvider<ConnectivityNotifier, bool>((ref) {
  return ConnectivityNotifier();
});
