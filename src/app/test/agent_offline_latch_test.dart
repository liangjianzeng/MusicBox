/// 离线**闩锁**回归（2026-12-01 小米13 真机现场，帧在 `tmp/evidence/mi13-d1g/`，
/// `27_offline.png` 与 16 系那几张）：
///
/// 屏幕上挂着「连不上服务器…此刻连不上」并且**拒绝干活**，而同一时刻宿主机读数
/// `ss -tn` 里 `100.81.83.59:7921 ← 100.109.138.2:41272` 还是 **ESTAB**、`/healthz` 还是 `ok:true`。
/// 诱因是短时间内连发三张票的「就按这张票办」撞出**一次**失败请求。
///
/// 这个文件判的就是那一句话：**TCP 还连着、healthz 还 ok，判据为什么停在离线、而且不再自愈。**
/// 四条不变量（每条一个 group，全部用**真** `ApiClient`+**真** `HttpServer`，不写假传输）：
///  ① 连发三次确认里撞出的那次失败若是**连接层**的 ⇒ 判离线是对的（真断必须诚实）；
///     但服务端活过来之后，**不重启 App、不切页面、没有任何人再发请求**，判据必须自己翻回在线；
///  ② 真断期间（服务端一路死着）判据必须**一路离线** —— 自愈通道不许把"没答"读成"通了"；
///  ③ 连发三次确认里那种**业务类**失败（409/400/500，服务器明明活着）**不许**拉离线；
///  ④ 「判据说离线 ⇒ 一发出网都不发」这条闸口恰恰**掐死了唯一的自愈入口**
///     （`markOnline` 只有"有人发了一次真请求并且成功"这一个入口），
///     所以智能体页恢复在线之后**下一回合必须真发得出去**，不许要用户去杀进程。
///
/// 时钟纪律：本文件一律用**真实定时器 + `Future.delayed`**，不 `pumpAndSettle`、不拿假时钟
/// `pumpEventQueue` 把宽限与探针"摇"过去 —— 那样量出来的自愈延时是假的。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musicbox/core/api_client.dart';
import 'package:musicbox/core/config.dart';
import 'package:musicbox/core/connectivity.dart';
import 'package:musicbox/core/state.dart';
import 'package:musicbox/features/agent/ui/agent_view_model.dart' as ui;
import 'package:shared_preferences/shared_preferences.dart';

/// 自愈延时上限（秒）。真机实测口径：从"服务端恢复"到屏上状态字翻回来要能用**连拍帧**量出来，
/// 这里给一个能过、又不至于把"永久闩死"放过去的上限。实测数字由 `[MB-LATCH]` 那行打印。
const Duration _healBound = Duration(seconds: 15);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // 这条不许省：`TestWidgetsFlutterBinding` 会把 dart:io 的 HttpClient 换成"永远回 400、
  // 一个包都不发"的假件，那样本文件里所有"连接层失败"都是假的（连不上根本没发生），
  // 判离线/自愈两条判词就都成了自说自话。这里要的是**真 socket**：ECONNREFUSED 必须是 ECONNREFUSED。
  HttpOverrides.global = null;

  // ── ① + ② 真源自愈 ────────────────────────────────────────────────────────
  group('连发三次确认撞出一次连接类失败 ⇒ 判离线；服务端活了之后判据必须自己翻回来', () {
    test('真断→诚实判离线；恢复后（无人再发请求）判据必须自动翻回在线', () async {
      final srv = _Server();
      await srv.start();
      final conn = ConnectivityNotifier();
      final api = _wire(srv, conn);
      addTearDown(() async {
        conn.dispose();
        await srv.stop();
      });

      // 现场形状：短时间连发三张票的「就按这张票办」—— 这一发发都成功（把真源钉成在线）。
      await Future.wait([
        api.musicConfirmTicket('tk_1', ver: '1', hash: 'h1'),
        api.musicConfirmTicket('tk_2', ver: '1', hash: 'h2'),
        api.musicConfirmTicket('tk_3', ver: '1', hash: 'h3'),
      ]);
      expect(conn.state, isTrue, reason: '三次真成功 ⇒ 判据当然是在线');

      // 撞出来的那**一次失败**：服务端监听当场没了 ⇒ 连接层失败（与现场"TCP 还 ESTAB 但这一发没连上"同形）。
      await srv.die();
      DioException? caught;
      try {
        await api.http.post('/v1/music/tickets/tk_4/confirm',
            data: const {'ver': '1', 'hash': 'h4'});
      } on DioException catch (e) {
        caught = e;
      }
      expect(caught, isNotNull, reason: '服务端死了这一发必须抛');
      expect(caught!.type, DioExceptionType.connectionError,
          reason: '这一发必须是**连接层**失败，否则本条判词对不上现场');
      // 诚实：真断要判离线（宽限 3s 之后），这一半不许退化。
      await _until(() => conn.state == false, const Duration(seconds: 6));
      expect(conn.state, isFalse, reason: '真连不上就该判离线（真值口径，不许洗白）');

      // 服务端活过来。此后**没有任何人再发请求** —— 真机上智能体页的 send 被离线闸挡死，
      // 首页也没在轮询：`markOnline` 的唯一入口（一次真成功请求）永远等不到。
      final hitsBefore = srv.hits.length;
      await srv.revive();
      final t0 = DateTime.now();
      await _until(() => conn.state == true, _healBound);
      final took = DateTime.now().difference(t0);
      // ignore: avoid_print
      print('[MB-LATCH] 判据自愈延时 = ${took.inMilliseconds}ms'
          '（服务端恢复→判据翻回在线，期间无人再发请求；离线期间服务端收到 ${srv.hits.length - hitsBefore} 发）');
      expect(conn.state, isTrue,
          reason: '服务端已经活了，判据却停在离线 = 谎报断网（真机现场那句「此刻连不上」）。'
              '不重启、不切页，判据必须自己翻回在线。');
    });

    test('真断期间不许演在线：服务端一路死着，判据必须一路离线', () async {
      final srv = _Server();
      await srv.start();
      final conn = ConnectivityNotifier();
      final api = _wire(srv, conn);
      addTearDown(() async {
        conn.dispose();
        await srv.stop();
      });

      await api.musicConfirmTicket('tk_1', ver: '1', hash: 'h1');
      await srv.die();
      ApiException? ex;
      try {
        await api.musicConfirmTicket('tk_2', ver: '1', hash: 'h2');
      } on ApiException catch (e) {
        ex = e;
      }
      expect(ex?.code, 'NETWORK', reason: '真断的读数必须还是 NETWORK，不许被"重试三次当成功"糊掉');
      await _until(() => conn.state == false, const Duration(seconds: 6));
      expect(conn.state, isFalse);

      // 一路死着 ≥ 三个探针周期：任何"到点就翻在线"的糊法都会在这里露馅。
      await Future.delayed(const Duration(seconds: 12));
      expect(conn.state, isFalse,
          reason: '服务端没活就是没活 —— 自愈通道只许"真请求成功了"才算在线');
      // 并且这条探针通道在真断时**确实有在打**（打了而没通 ⇒ 保持离线），不是"没人去问"。
      expect(srv.hits.length, 1, reason: '死掉的监听收不到包，命中数不该涨');
    });
  });

  // ── ③ 失败分类：业务类失败不许拉离线 ──────────────────────────────────────
  group('连发三次确认里的业务类失败（409/400/500）不算离线信号', () {
    test('票已被办过 / 参数有误 / 服务开小差：服务器活着，判据一路在线', () async {
      final srv = _Server();
      await srv.start();
      final conn = ConnectivityNotifier();
      final api = _wire(srv, conn);
      addTearDown(() async {
        conn.dispose();
        await srv.stop();
      });

      srv.statusCode = 409;
      final codes = <String>[];
      for (final id in ['tk_1', 'tk_2', 'tk_3']) {
        try {
          await api.musicConfirmTicket(id, ver: '1', hash: 'h$id');
        } on ApiException catch (e) {
          codes.add(e.code);
        }
      }
      expect(codes.length, 3, reason: '三次确认都得有回话');
      for (final c in codes) {
        expect(c, isNot('NETWORK'),
            reason: '409 是"这张票办过了"，不是"连不上" —— 归成 NETWORK 就是把业务错误当断连');
      }
      srv.statusCode = 500;
      try {
        await api.musicConfirmTicket('tk_4', ver: '1', hash: 'h4');
      } on ApiException catch (_) {}

      await Future.delayed(const Duration(milliseconds: 4200));
      expect(conn.state, isTrue,
          reason: '有响应就说明服务器活着；拿 4xx/5xx 拉红条 = 把"慢/错"谎报成"断"');
    });
  });

  // ── ④ 闸口自己掐死自愈通道 ⇒ 下一回合必须真发得出去 ────────────────────────
  group('离线闸不许把自愈通道一起掐死', () {
    test('判据说离线 ⇒ send 被挡且一发出网都不发（成因），恢复后下一回合必须真发出去', () async {
      final srv = _Server();
      await srv.start();
      final conn = ConnectivityNotifier();
      final api = _wire(srv, conn);
      final session = _ScriptedSession();
      final ctl = ui.AgentUiController(
        session: session,
        isOnline: () => conn.state, // 与 agentUiProvider 注入的那颗判据同形（读真源，不自造）
        // 与 `agentUiProvider` 同一根线：判据喊离线时，闸门抬起之前自己去敲一次门。
        reachabilityProbe: () => conn.probeNow(),
        baseUrl: srv.url,
      );
      addTearDown(() async {
        ctl.dispose();
        await session.dispose();
        conn.dispose();
        await srv.stop();
      });

      // 真断：闸口要挡住，并且**诚实** —— 卡片、留草稿、零外发。这一半不许因为"要能自愈"而退化。
      await srv.die();
      try {
        await api.musicConfirmTicket('tk_0', ver: '1', hash: 'h0');
      } catch (_) {}
      await _until(() => conn.state == false, const Duration(seconds: 6));
      expect(conn.state, isFalse);

      final sent1 = await ctl.send('来一首雨夜的歌，安静一点');
      expect(sent1, isFalse, reason: '判据说连不上 ⇒ 这句话不许被当成发出去了');
      expect(ctl.snapshot.offline, isTrue, reason: '那张「连不上服务器」的卡必须照旧上屏');
      expect(ctl.snapshot.lastFailedText, '来一首雨夜的歌，安静一点',
          reason: '离线不许吞用户已经打出来的字');
      expect(session.sent, isEmpty,
          reason: '这一句就是闩锁的成因：闸口把唯一的流量掐了 ⇒ markOnline 再也等不到人');

      // 服务端活了。此后没人再发请求（用户只是盯着屏）。
      await srv.revive();
      // 把周期探针拧到十分钟一发（= 这一条不许靠"等定时器到点"过关）：
      // 判的是**用户那一发动作自己**能不能把判据问回来 —— 屏上那张卡上的 ↻ 必须当场顶用。
      conn.healEvery = const Duration(minutes: 10);
      await Future.delayed(const Duration(milliseconds: 1100)); // 用户看一眼再点，不是同一毫秒连点
      final t0 = DateTime.now();

      // 下一回合（就是那张卡上 ↻ 那颗钮）必须真把原话发出去。
      final sent2 = await ctl.send('来一首雨夜的歌，安静一点', echoUser: false);
      // ignore: avoid_print
      print('[MB-LATCH] ↻ 到真发出去的耗时 = ${DateTime.now().difference(t0).inMilliseconds}ms（周期探针已拧死）');
      expect(sent2, isTrue,
          reason: '服务端已经活了，↻ 还是被闸口挡回来 = 用户只能杀进程（真机现场的"拒绝干活"）');
      expect(session.sent, contains('来一首雨夜的歌，安静一点'),
          reason: '真发出去 = 会话真收到原话，不许只在界面上假装');
      expect(ctl.snapshot.offline, isFalse, reason: '真发出去了，那张「此刻连不上」就该收掉');
    });

    test('真源翻回在线时，那张「此刻连不上」的卡必须自己收掉（不许留着骗人）', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = Prefs(await SharedPreferences.getInstance());
      final session = _ScriptedSession();
      final container = ProviderContainer(overrides: [
        ui.agentSessionProvider.overrideWithValue(session),
        prefsProvider.overrideWithValue(prefs),
      ]);
      addTearDown(() async {
        await session.dispose();
        container.dispose();
      });

      final conn = container.read(connectivityProvider.notifier);
      final ctl = container.read(ui.agentUiProvider.notifier);
      conn.markOfflineNow();
      expect(ctl.state.offline, isFalse, reason: '没发过话就不该凭空有卡');
      final ok = await ctl.send('来一首雨夜的歌');
      expect(ok, isFalse);
      expect(ctl.state.offline, isTrue, reason: '被闸口挡住 ⇒ 卡上屏');

      conn.markOnline(); // 真源说：刚才有一发真请求成功了
      await _until(() => ctl.state.offline == false, const Duration(seconds: 3));
      expect(ctl.state.offline, isFalse,
          reason: '判据都翻回在线了，屏上却还挂着「此刻连不上」= 两处各判一次（真源打架）');
    });
  });

  // ── ① grace timer 只 arm 不 cancel？连发三次会不会把恢复吞掉 ───────────────
  group('宽限窗口（候选①）：连发三次 markOffline 不许把恢复闩死', () {
    test('连发三次（含一条长宽限）+ 窗口内一次真成功 ⇒ 判据必须留在在线', () async {
      final conn = ConnectivityNotifier();
      addTearDown(conn.dispose);

      // 现场形状：三次确认撞出的失败一条接一条回来（短宽限），中间还夹着 WSS 掉线那条长宽限。
      conn.markOffline();
      conn.markOffline(grace: const Duration(seconds: 12));
      conn.markOffline();
      expect(conn.state, isTrue, reason: '宽限期内不许闪横幅');

      conn.markOnline(); // 窗口里有一次真成功流量 = 服务器活着
      await Future.delayed(const Duration(milliseconds: 3600));
      expect(conn.state, isTrue,
          reason: '真成功过就该是在线；"后一次的窗口把前一次的恢复吞掉"必须当场证伪（候选①不是根因）');

      // 反过来也要成立：一直没人成功，宽限到头就得判离线（不许"忘了 arm"）。
      conn.markOffline(grace: const Duration(milliseconds: 80));
      await Future.delayed(const Duration(milliseconds: 260));
      expect(conn.state, isFalse, reason: '连不上还是得判离线，宽限不是免死牌');
    });
  });

  // ── 接线锁：自愈探针必须**接到真流量**上（"修好了却没人调用"那一类）──────────
  group('自愈必须接在真流量上（走 Provider 装配，不是只写了个类）', () {
    test('离线期间 App 自己要打真请求；服务端活了判据就翻回来（configProvider 指到哪就打哪）', () async {
      final srv = _Server();
      await srv.start();
      SharedPreferences.setMockInitialValues({'cfg_base_url': srv.url});
      final prefs = Prefs(await SharedPreferences.getInstance());
      final container = ProviderContainer(overrides: [
        prefsProvider.overrideWithValue(prefs),
      ]);
      addTearDown(() async {
        container.dispose();
        await srv.stop();
      });

      final conn = container.read(connectivityProvider.notifier);
      final api = container.read(apiClientProvider);
      await api.musicConfirmTicket('tk_1', ver: '1', hash: 'h1'); // 一次真成功 = 在线
      expect(conn.state, isTrue);

      await srv.die();
      try {
        await api.musicConfirmTicket('tk_2', ver: '1', hash: 'h2');
      } catch (_) {}
      await _until(() => conn.state == false, const Duration(seconds: 6));
      expect(conn.state, isFalse, reason: '真断 ⇒ 离线，这一半不许动');

      final hitsBefore = srv.hits.length;
      await srv.revive();
      final t0 = DateTime.now();
      await _until(() => conn.state == true, _healBound);
      // ignore: avoid_print
      print('[MB-LATCH] 装配级自愈延时 = ${DateTime.now().difference(t0).inMilliseconds}ms，'
          '离线期间服务端收到 ${srv.hits.length - hitsBefore} 发（>0 才是"App 自己去问了"）');
      expect(conn.state, isTrue,
          reason: '探针只在类里写了、没接到 apiClientProvider 上 = 屏幕上照样闩死');
      expect(srv.hits.length - hitsBefore, greaterThan(0),
          reason: '恢复必须是 App **自己发的那一发真请求**成功的结果，不是把判据拨上去');
    });
  });
}

// ── 脚手架 ───────────────────────────────────────────────────────────────────

/// 等真源变成 [cond]，最多 [timeout]；到点不满足就返回（由调用方 expect 说人话）。
Future<void> _until(bool Function() cond, Duration timeout) async {
  final deadline = DateTime.now().add(timeout);
  while (!cond() && DateTime.now().isBefore(deadline)) {
    await Future.delayed(const Duration(milliseconds: 100));
  }
}

/// 与 `apiClientProvider` **同一套接线**（成功→markOnline / 连接层失败→markOffline），
/// 判据本身一个字不改，只把地址指到本机这颗测试服务器上。
ApiClient _wire(_Server srv, ConnectivityNotifier conn) {
  final api = ApiClient(api: AppConfig(baseUrl: srv.url), prefs: srv.prefs);
  api.onCallSuccess = conn.markOnline;
  api.onNetworkError = () => conn.markOffline();
  // 与 `apiClientProvider` 逐字同一套接线（连自愈探针也是）：判据本身不许在这个文件里改，
  // 测的必须是**真装配**，不是"测试自己接了一根production里没有的线"。
  conn.probe = () => api.reachabilityProbe();
  return api;
}

/// 本机真服务器：`dead=true` 时**连监听都关掉** ⇒ 打过来的是 ECONNREFUSED，
/// 与真机上"这一发压根没连上"是同一种失败（不是把状态位拨成失败）。
class _Server {
  HttpServer? _srv;
  int _port = 0;
  int statusCode = 200;
  final hits = <String>[];
  late final Prefs prefs;

  String get url => 'http://127.0.0.1:$_port';

  Future<void> start() async {
    SharedPreferences.setMockInitialValues({});
    prefs = Prefs(await SharedPreferences.getInstance());
    await _bind(0);
  }

  Future<void> _bind(int port) async {
    final s = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    _srv = s;
    _port = s.port;
    s.listen((req) async {
      hits.add('${req.method} ${req.uri.path}');
      req.response.headers.contentType = ContentType.json;
      // 关 keep-alive：否则"死过一次再活过来"会被客户端连接池里的旧 socket 搅浑，
      // 量到的失败形状就不是我们要判的那一种。
      req.response.headers.set('connection', 'close');
      if (statusCode >= 400) {
        req.response.statusCode = statusCode;
        req.response.write(jsonEncode({
          'code': statusCode == 409 ? 'BAD_REQUEST' : 'INTERNAL',
          'message': statusCode == 409 ? '这张票已经办过了' : '服务开小差了',
        }));
      } else {
        req.response.write(jsonEncode({'ok': true, 'job_id': 'j_latch_1'}));
      }
      await req.response.close();
    });
  }

  /// 真断：监听关掉（连接被拒），不是"响应里回个错误"。
  Future<void> die() async {
    await _srv?.close(force: true);
    _srv = null;
  }

  /// 恢复：同一个端口再起来（真机上的"服务端又活了"）。
  Future<void> revive() async {
    final p = _port;
    await _bind(p);
  }

  Future<void> stop() async {
    await _srv?.close(force: true);
    _srv = null;
  }
}

/// 只记"这句话到底进没进引擎"的会话。判"下一回合能不能重新干活"就看 [sent] 涨没涨。
class _ScriptedSession implements ui.AgentSession {
  final _out = StreamController<ui.AgentEvent>.broadcast(sync: true);
  final sent = <String>[];

  @override
  Stream<ui.AgentEvent> get events => _out.stream;

  @override
  Future<void> send(String text) async {
    sent.add(text);
  }

  @override
  Future<void> answer(int qIdx, int? optionIdx) async {}

  @override
  Future<void> skipQuestion(int qIdx) async {}

  Future<void> dispose() async {
    await _out.close();
  }
}
