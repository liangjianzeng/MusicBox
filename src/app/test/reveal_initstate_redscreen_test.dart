// D1 回归钉（2026-12-01 小米13 真机 debug 红屏：出歌批次跑完跳 RevealPage 当场红底黄字，
// 正堵着出歌路。证据帧 tmp/evidence/mi13-websearch/64-job-submitted、65-current-screen）。
//
// 修复前屏上原文（判词钉在这里，回归时不许把它"改没了"还自称修好）：
//   dependOnInheritedWidgetOfExactType<_ScaffoldMessengerScope>() or
//   dependOnInheritedElement() was called before _RevealPageState.initState() completed.
//
// 病根：reveal_page.dart 的 initState() 里抓 messenger ——
//   `_messenger = ScaffoldMessenger.of(context);`
// 那是一次继承型依赖登记，框架 debug 下明令禁止在 initState() 完成之前查祖先
// （flutter/packages/flutter/lib/src/widgets/framework.dart:5963 抛的正是上面那句）。
// 正解是 didChangeDependencies()：它在 initState 返回之后、首帧 build 之前被调
// （framework.dart:5877，此时 _debugLifecycleState 已是 initialized），
// 既满足"必须在 dispose 之前抓到"，又是框架自己给出的合法位置。
//
// 钉两件事，缺一条都算没修：
//  1) 整页 pump **不再抛** —— 抛了就是红屏回来了；
//  2) 退出时那条「已存进曲库 · 暂存」的 snackbar 必须还在、暂存架必须真写过 ——
//     红屏的病根是抓早了，把 snackbar 删掉是拿症状当病（用户点出去就再也不知道这几首去了哪）。
//
// 测试环境的坑（都踩过）：整页 pump **不许用 pumpAndSettle / pumpEventQueue** ——
// 创建页的 CreationBackdrop 与 AgentThinkingTile 挂着无限动画，假时钟下永远 settle 不完，
// 直接挂死到超时。下面一律固定帧数 pump；需要真异步的地方用 tester.runAsync。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musicbox/core/models.dart';
import 'package:musicbox/features/create/reveal_page.dart';
import 'package:musicbox/features/create/shelf_store.dart';
import 'package:musicbox/features/player/player_provider.dart';

/// 修复前的原话。红屏回来时必须还是这一句，否则说明钉错了地方。
const _preFixError =
    'dependOnInheritedWidgetOfExactType<_ScaffoldMessengerScope>() or '
    'dependOnInheritedElement() was called before '
    '_RevealPageState.initState() completed.';

const _shelfHint = '这几首已存进「曲库 · 暂存」，回来点它就能接着听';

/// 退出留档是真写了，不是只弹了句好话
class _RecordingShelf extends StateNotifier<List<ShelfSession>>
    implements ShelfNotifier {
  _RecordingShelf() : super(const []);

  final List<String> savedJobIds = [];

  @override
  Future<ShelfSession> save({
    required String jobId,
    required String title,
    required TaskBrief brief,
    List<Candidate>? candidates,
    Map<String, String>? adopted,
  }) async {
    savedJobIds.add(jobId);
    return ShelfSession(
      jobId: jobId,
      title: title,
      brief: brief,
      candidates: candidates ?? const [],
      adopted: adopted ?? const {},
      createdAt: 0,
      updatedAt: 0,
    );
  }

  @override
  Future<void> markAdopted(String jobId, String candidateId, String workId) async {}

  @override
  Future<void> remove(String jobId) async {}

  @override
  Future<void> pruneFullyAdopted() async {}

  @override
  void registerRetry(String jobId, Future<String?> Function() handler) {}

  @override
  Future<String?> Function()? retryHandler(String jobId) => null;

  @override
  Future<String?> retry(String jobId) async => null;
}

Candidate _cand(int seq) => Candidate(
      id: 'cand_$seq',
      seq: seq,
      title: '候选 $seq',
      audioUrl: 'https://example.com/$seq.mp3',
      durationSec: 96.0,
      format: 'mp3',
      // waveformUrl 故意留空：_loadPeaks 会走 _api.fetchPeaks 打真网络，测试要保持封闭
      waveformUrl: null,
    );

/// 固定帧数推进：本页有无限动画，pumpAndSettle 会挂死，这里只按帧数走。
Future<void> _pumpFrames(WidgetTester tester, int frames,
    [Duration step = const Duration(milliseconds: 40)]) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(step);
  }
}

/// 把 RevealPage 真推进栈（和线上一样用 MaterialPageRoute push，不用 home 直挂 ——
/// home 直挂时 pop 完连个宿主都没了，弹不出退出提示）。
/// 返回 (navigator, shelf)，以及 pumpWidget 期间逃逸出来的异常。
Future<({NavigatorState nav, _RecordingShelf shelf, Object? pumpError})>
    _openReveal(WidgetTester tester, {int count = 3}) async {
  final shelf = _RecordingShelf();
  NavigatorState? nav;
  Object? pumpError;
  try {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        // 真 PlayerNotifier：initState 里订阅了 positionStream/durationStream，
        // 用假的等于把这次要钉的那段代码绕过去
        playerProvider.overrideWith((ref) => PlayerNotifier(ref)),
        shelfProvider.overrideWith((ref) => shelf),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) {
              nav = Navigator.of(context);
              return const SizedBox.expand();
            },
          ),
        ),
      ),
    ));
  } catch (e) {
    pumpError = e;
  }
  try {
    nav!.push(MaterialPageRoute<void>(
      builder: (_) => RevealPage(
        jobId: 'job_d1',
        candidates: [for (var i = 1; i <= count; i++) _cand(i)],
        brief: const TaskBrief(action: '生成', prompt: '深夜加班听的歌', count: 3),
      ),
    ));
  } catch (e) {
    pumpError ??= e;
  }
  await _pumpFrames(tester, 12);
  return (nav: nav!, shelf: shelf, pumpError: pumpError);
}

/// 取某个成员方法的源码体（大括号配对）。用来钉"抓 messenger 这件事写在哪个方法里"。
String? _bodyOf(String src, String signature) {
  final at = src.indexOf(signature);
  if (at < 0) return null;
  final open = src.indexOf('{', at);
  if (open < 0) return null;
  var depth = 0;
  for (var i = open; i < src.length; i++) {
    if (src[i] == '{') {
      depth++;
    } else if (src[i] == '}') {
      depth--;
      if (depth == 0) return src.substring(open, i + 1);
    }
  }
  return src.substring(open);
}

void main() {
  group('D1 揭晓页 initState 红屏（真机 2026-12-01 小米13）', () {
    testWidgets('整页 pump 不再抛：initState 里查祖先就是这次的红屏', (tester) async {
      final r = await _openReveal(tester);

      // pumpWidget/push 路径上的异常 + 被 ErrorWidget 兜住的异常，两条路都查
      Object? err = r.pumpError;
      err ??= tester.takeException();

      expect(err, isNull,
          reason: '修复前这里就是红屏，屏上原文：$_preFixError '
              '—— 抓 messenger 只能放在 didChangeDependencies（initState 之后、build 之前）');
      expect(find.byType(ErrorWidget), findsNothing,
          reason: 'ErrorWidget 就是真机上那块红底黄字；它出现即等于 D1 复发');
      // 页面确实建起来了（不是"抛了所以什么都没渲染"那种假绿）
      expect(find.text('候选 1/3'), findsOneWidget);
    });

    testWidgets('退出提示不许被"消红屏"消掉：pop 之后 snackbar 必须还在，暂存架必须真写',
        (tester) async {
      final r = await _openReveal(tester);
      expect(r.pumpError, isNull,
          reason: '前置条件：页面得先建起来。修复前的红屏原文：$_preFixError');
      tester.takeException();

      // 微任务里那次挂架（"立刻被杀进程也找得回来"）要真发生
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _pumpFrames(tester, 4);
      expect(r.shelf.savedJobIds, contains('job_d1'),
          reason: '进页面就挂架是"点出去就不见了"的根治点，不许顺手砍掉');

      r.nav.pop();
      // 反向转场跑完才会 dispose，固定帧数推够，别用 pumpAndSettle
      await _pumpFrames(tester, 15);
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _pumpFrames(tester, 6);

      expect(find.text(_shelfHint), findsOneWidget,
          reason: '这条提示是 dispose 里用"提前抓好的 messenger"弹的：'
              '红屏的病根是抓早了（$_preFixError），不是这条提示本身。'
              '删它等于把症状当病 —— 用户点出去就再也不知道这几首去了哪');
      expect(tester.takeException(), isNull, reason: 'dispose 路径也不许再抛');
    });

    testWidgets('✕ 收起（popUntil）这条退出路径也要留下暂存，且 dispose 不抛',
        (tester) async {
      final r = await _openReveal(tester);
      expect(r.pumpError, isNull, reason: '修复前红屏原文：$_preFixError');
      tester.takeException();

      expect(find.text('候选 1/3'), findsOneWidget);

      await tester.tap(find.byTooltip('收起（自动存进暂存架）'));
      await _pumpFrames(tester, 15);
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _pumpFrames(tester, 6);

      expect(find.text('候选 1/3'), findsNothing, reason: '✕ 之后页面得真退出');
      expect(r.shelf.savedJobIds, isNotEmpty,
          reason: '✕ 退出也得把现场落到「曲库 · 暂存」—— 这是"点出去就不见了"的根治点');
      expect(find.text(_shelfHint), findsOneWidget,
          reason: '✕ 是外部退出，不是内部跳转，必须告诉用户这几首去了哪');
      expect(tester.takeException(), isNull, reason: 'dispose 里用缓存 messenger 不许再抛');
    });
  });

  group('D1 静态钉（防止有人再把 messenger 抓回 initState）', () {
    const path = 'lib/features/create/reveal_page.dart';

    test('initState 里不许再出现 ScaffoldMessenger 查祖先', () {
      final f = File(path);
      if (!f.existsSync()) return; // 只在能从包根读到源码时生效，不误伤别的运行目录
      final init = _bodyOf(f.readAsStringSync(), 'void initState()');
      expect(init, isNotNull, reason: 'initState 还在不在？');
      expect(init, isNot(contains('ScaffoldMessenger')),
          reason: '$_preFixError —— initState 完成之前查祖先，debug 下当场红屏');
    });

    test('抓 messenger 必须落在 didChangeDependencies（initState 之后、build 之前）', () {
      final f = File(path);
      if (!f.existsSync()) return;
      final did = _bodyOf(f.readAsStringSync(), 'void didChangeDependencies()');
      expect(did, isNotNull, reason: '没有 didChangeDependencies，messenger 就没地方抓');
      expect(did, contains('ScaffoldMessenger.of(context)'),
          reason: 'dispose 里要用缓存的 messenger，必须在 dispose 之前抓到手；'
              'didChangeDependencies 是唯一同时满足"initState 已完成"和"还没卸载"的位置');
    });
  });
}
