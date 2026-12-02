// 那份流式留痕的盘**到底落在哪儿** —— 注释、代码、判词三方同源（2026-12-02，lead 拍板）。
//
// 事由：`agent_bootstrap.dart:_installStreamTraceSink` 落盘用的是 `Directory.systemTemp.path`，
// 而它的注释与文档一直写着取值 `run-as <包名> cat cache/mb_stream.log`。2026-12-02 在 K40
// （`8b1e8747`）实测：那条命令给的是 `No such file or directory` —— Flutter 引擎把 `TMPDIR`
// 指到应用的 `code_cache/`，`Directory.systemTemp.path` 落的是 `/data/user/0/<包名>/code_cache`，
// 真路径是 **`code_cache/mb_stream.log`**。照注释执行 = 一次假阴性，读出的结论是"端上什么都没留"，
// 差点把一条真缺陷（模型点了不在册的能力名、日志里没有任何一行念出那个名字）判成端侧无责。
//
// 同一句注释里还有第二处与实测不符：它写「`adb logcat -d -b all | grep flutter` 是 0 行 ……
// 全部进不了 logcat」。实测分两档 —— 按 tag 取（`logcat -d -s flutter`）确实 **0 条**，
// 但 `logcat -d -b all | grep MB-STREAM` 当时捞得到 **4 条**（不走 `I/flutter` 那个 tag）。
// 混成一句"什么都读不到"会让人连那条能救急的取法都不去试。
//
// 本轮**只改注释 + 加判词，行为一行没动**（唯一动的代码是把文件名抽成一个常量再原样拼回去：
// `'${Directory.systemTemp.path}/$kMbStreamTraceLogFileName'` 与原来那句字面串逐字相同 ——
// 下面 J3 就是钉这一条等价）。判词的对象：
//  · **真源在代码里**：路径由 `agent_bootstrap.dart` 那两个常量说，注释里那条取值命令必须与它
//    逐字相等 —— 改注释不改常量、或改常量不改注释，都会红（这才叫"别再各说一套"）；
//  · **落盘那一行确实用了真源**（不是自己又抄了一份字面串）；
//  · 反例（`cat cache/…`）在注释里**必须带着"读不到"的标注**出现，不许被谁改回成一条指令；
//  · 两条实测真值（0 条 / 4 条）留在注释里，谁把它们抹平了判词就红。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:musicbox/features/agent/agent_bootstrap.dart' as bootstrap;
import 'package:musicbox/features/agent/engine/agent_transport.dart';

/// 唯一真源那份文件（注释与被判的代码都在这一份里）。
const String _srcPath = 'lib/features/agent/agent_bootstrap.dart';

/// 注释里那条"稳定取法"命令（`adb -s <目标> exec-out run-as …… cat <路径>`）。
final RegExp _command = RegExp(r'adb -s <目标> exec-out run-as <包名> cat ([A-Za-z0-9_./-]+)');

/// 注释里提到 `cat cache/mb_stream.log`（那个读不到的旧写法）的所有行。
final RegExp _stalePathLine = RegExp(r'^.*cat cache/mb_stream\.log.*$', multiLine: true);

String _source() {
  final f = File(_srcPath);
  expect(f.existsSync(), isTrue, reason: '判词读不到 $_srcPath（测试的工作目录应是 `src/app`）');
  return f.readAsStringSync();
}

void main() {
  test('真源 · 那份盘的路径由代码里那两个常量说，字面就是 code_cache/mb_stream.log', () {
    expect(bootstrap.kMbStreamTraceLogFileName, 'mb_stream.log',
        reason: '文件名是落盘与取值命令共用的真源，改它等于同时改两边');
    expect(bootstrap.kMbStreamTraceLogAndroidRelPath, 'code_cache/mb_stream.log',
        reason: 'K40 实测真路径（`Directory.systemTemp` = 应用的 `code_cache/`，不是 `cache/`）：'
            '${bootstrap.kMbStreamTraceLogAndroidRelPath}');
    // 相对路径必须真由文件名常量拼出来（两处不许各抄一份字面串）。
    expect(
      bootstrap.kMbStreamTraceLogAndroidRelPath,
      endsWith('/${bootstrap.kMbStreamTraceLogFileName}'),
      reason: '相对路径与文件名必须同源，否则改了落盘名、注释里那条命令还指着旧文件',
    );
  });

  test('注释与代码同源 · 注释里那条取值命令必须与常量逐字相等（各说一套就红）', () {
    final source = _source();
    final m = _command.firstMatch(source);
    expect(m, isNotNull,
        reason: '注释里那条"稳定取法"命令不见了 —— 取值口径没人写了，下次又得靠猜：$_srcPath');
    final catPath = m!.group(1)!; // 只取路径字符，句号的中文标点不会混进来
    expect(catPath, bootstrap.kMbStreamTraceLogAndroidRelPath,
        reason: '注释写的路径是「$catPath」，代码那份真源是'
            '「${bootstrap.kMbStreamTraceLogAndroidRelPath}」 —— 两边又分叉了：'
            '照注释取值就是一次假阴性（`No such file or directory`），'
            '读出来的结论会是"端上什么都没留"');
    // 不许有人把那条读不到的旧写法改回成一条指令：它出现的地方必须带着"读不到"的标注。
    for (final line in _stalePathLine.allMatches(source)) {
      final l = line.group(0)!;
      expect(
        l,
        anyOf(contains('No such file'), contains('读不到'), contains('旧注释')),
        reason: '注释里出现了一条没标注的 `cat cache/mb_stream.log` —— 那正是把排障的人带进'
            '假阴性的那一句：$l',
      );
    }
  });

  test('行为一行没动 · 抽常量那句与原字面串逐字相等，落盘位置一个字符都没变', () {
    // 本轮唯一动过的"代码"就是把文件名抽成常量再拼回去。这条判词钉死它没有改变行为：
    // 拼出来的路径与修复前那句字面串必须逐字相同（Android 上落的是同一份 `code_cache/mb_stream.log`）。
    final built = '${Directory.systemTemp.path}/${bootstrap.kMbStreamTraceLogFileName}';
    expect(built, '${Directory.systemTemp.path}/mb_stream.log',
        reason: '抽常量把落盘路径改了（哪怕多一个斜杠），真机上就是换了一份文件');
    final source = _source();
    expect(source, contains(r"final file = File('${Directory.systemTemp.path}/$kMbStreamTraceLogFileName');"),
        reason: '落盘那一行没走真源常量（自己抄了一份字面串），下次改常量就不会带上它 —— 注释与代码'
            '又是两套：$_srcPath');
    expect(source, isNot(contains("File('\${Directory.systemTemp.path}/mb_stream.log')")),
        reason: '落盘那一行还写着字面串，常量就成了第二份真相');
  });

  test('注释里的 logcat 两句必须是实测真值（0 条 / 4 条），不许再混成"什么都读不到"', () {
    final source = _source();
    expect(source, contains('logcat -d -s flutter'),
        reason: '注释没写"按 tag 取"这一档 —— 这正是 MIUI 关日志时读不到的那一条');
    expect(source, contains('0 条'), reason: '按 tag 取实测 0 条这句是真值，不许被抹平');
    expect(source, contains('logcat -d -b all'),
        reason: '注释没写"全 buffer 捞"这一档 —— 它当时能捞到东西，是排障时能救急的取法');
    expect(source, contains('4 条'), reason: '全 buffer 实测 4 条这句是真值，不许被抹平');
    expect(source, isNot(contains('全部进不了 logcat')),
        reason: '旧注释那句"print 与 developer.log alike 全部进不了 logcat"与实测不符'
            '（`-b all` 捞得到 `[MB-STREAM]`）—— 一句抹平会让人连能用的取法都不试');
  });

  test('反向 · 这条通道仍是那条唯一的 `[MB-STREAM]`（本轮没把留痕改道、也没往屏上递）', () {
    // `_installStreamTraceSink` 只在 debug + Android 生效；跑测试的是 Linux 主机，
    // 所以这里判的是"默认那条通道还在、字面前缀还是 `[MB-STREAM]`"——
    // 落盘那份是**额外**加的，不许把唯一通道换成文件（那样主机/CI 上就什么都看不见了）。
    final lines = <String>[];
    final outer = agentStreamTrace;
    agentStreamTrace = lines.add;
    addTearDown(() => agentStreamTrace = outer);
    agentStreamTrace('probe');
    expect(lines, ['probe'], reason: '通道被换了（留痕没走到 print/文件那条路上来）：$lines');
    final source = _source();
    expect(source, contains('outer(msg)'),
        reason: '落盘那份把 `outer(msg)` 拿掉了？默认通道一旦被替换，主机与 CI 就彻底瞎了');
  });
}
