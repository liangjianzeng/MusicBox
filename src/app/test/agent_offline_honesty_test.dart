/// 智能体「离线不许演」端侧用例（2026-11-28 真机拍桌子的回归网）。
///
/// 现场：顶部红横幅「连不上服务器 http://…:7900，当前可使用本地…」，同屏挂着两张绿卡
/// 「我翻出常用的做法 · 办好了」，加一句自我介绍「你好！我是 MusicBox 的创作助手…」，
/// 最后是一句「这次我没能给出可用的答复。你把要求再说具体一点，我重新来一次。」
/// 判词：「一没有执行中的反馈跟卡死了一样，二顶部那堆不知所谓，三感觉干不了活。」
///
/// 本文件只管两件事（都在 `engine/`，纯 Dart，不起 widget）：
///  1. 文案层：离线/没结果时必须说人话 —— 明说连不上、能干什么不能干什么、留一颗「重试」，
///     一个字不提钱，也不把我们的故障说成用户没说清楚；
///  2. 引擎层：**断网那一轮不许产生任何成功态**（连一张卡都不许多），必须老老实实按
///     [AgentStopReason.transport] 收口并带上可读原因。
///
/// 刻意**不碰** `ui/` 那三个正在改流式的文件（agent_view_model / agent_step_tile / agent_composer）：
/// 本文件钉的是它们要引用的常量与判据，落地 patch 由 lead 统一合。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:musicbox/features/agent/engine/agent_events.dart';
import 'package:musicbox/features/agent/engine/agent_messages.dart';
import 'package:musicbox/features/agent/engine/agent_offline_copy.dart';
import 'package:musicbox/features/agent/engine/agent_registry.dart';
import 'package:musicbox/features/agent/engine/agent_runner.dart';
import 'package:musicbox/features/agent/engine/agent_transport.dart';

/// 与 scripts/verify_agent_ui.mjs 同一张表（那边扫字面量，这里扫**语义**：
/// 机检认不出"把网络故障说成用户的锅"这种句子）。
const List<String> _priceWords = <String>[
  '⚡', '积分', '余额', '额度', '单价', '合计', '花钱', '扣费', '付费', '充钱', '充值',
  '花费', '价格', '计费', '收费', '钱', '扣', '费用', '成本', '免费', '涨价', '折扣',
];

/// 真机那句甩锅文案（已判为不许再出现）。
const String _blame = '你把要求再说具体一点';

void expectNoPriceWords(String text, String where) {
  for (final w in _priceWords) {
    expect(text.contains(w), isFalse, reason: '$where 里出现钱的字样「$w」：$text');
  }
}

/// 连不上服务器的假传输：一次都不许成功，也不许悄悄演个答复出来。
class _DeadTransport implements AgentTransport {
  int calls = 0;

  @override
  Future<AgentLlmReply> complete(AgentLlmRequest request) async {
    calls += 1;
    throw const AgentTransportException('NETWORK', '连不上服务，请稍后再试');
  }
}

/// 按脚本逐次抛异常 / 回包的假传输（用完重复最后一项）。
class _ScriptedTransport implements AgentTransport {
  _ScriptedTransport(this.script);

  final List<Object> script;
  int calls = 0;

  @override
  Future<AgentLlmReply> complete(AgentLlmRequest request) async {
    final item = script[calls < script.length ? calls : script.length - 1];
    calls += 1;
    if (item is AgentTransportException) throw item;
    return item as AgentLlmReply;
  }
}

void main() {
  group('离线卡：明说连不上、能干什么、不能干什么、留一颗钮', () {
    test('把在连的地址念出来，并给「重试 / 改地址」两颗钮', () {
      final card = agentOfflineCard(serverUrl: 'http://100.81.83.59:7900');
      expect(card.headline, contains('连不上服务器'));
      expect(card.body, contains('http://100.81.83.59:7900'),
          reason: '现场排障第一个问题永远是"它到底在连哪儿"，地址必须原样上屏');
      expect(card.hasRetry, isTrue, reason: '没有重试的降级等于把用户困死在这一页');
      expect(card.retryLabel, kAgentRetryLabel);
      expect(card.addressLabel, '改地址');
      expect(card.canLines, isNotEmpty);
      expect(card.cannotLines, isNotEmpty,
          reason: '"当前可使用本地功能"那种含糊话不算交代：得说清这次到底办不成什么');
      expect(card.cannotLines.join(), contains('做歌'));
      expect(card.cannotLines.join(), contains('任务单'));
      expect(card.cannotLines.join(), contains('进度'));
      expect(card.canLines.join(), contains('听'));
    });

    test('旧绿卡不许冒充这一轮的功劳：卡片里得替用户说破', () {
      final card = agentOfflineCard(serverUrl: 'http://a:1', staleCards: 2);
      expect(card.body, contains('上一次'),
          reason: '断网时屏幕上还挂着"办好了"的旧卡，用户会以为这一轮也干了活');
      // 2026-11-29 版面改版（任务 3）：步骤改「一步一卡 + 『刚才 N 步 · 看』」，
      // 这句跟着从「那 N 张卡」改成「那 N 步」—— 计数不许丢，只许换量词。
      expect(card.body, contains('2 步'));
    });

    test('地址没设时不许念出空串，也不许编一个', () {
      final card = agentOfflineCard(serverUrl: '   ');
      expect(card.body, contains('地址还没设'));
      expectNoPriceWords('${card.headline}${card.body}${card.canLines}${card.cannotLines}', '离线卡');
    });

    test('没拿到结果那句话：锅在我们，且留一颗钮（顶掉那句"把要求再说具体一点"）', () {
      expect(kAgentNoResultReply, isNot(contains(_blame)));
      expect(kAgentNoResultReply, contains('重试'));
      expect(kAgentNoResultReply, contains('我们这边'),
          reason: '必须明说是我们没拿到结果，不是用户表达能力问题');
      expectNoPriceWords(kAgentNoResultReply, '没结果文案');
      expect(kAgentOfflineKeptDraft, contains('重试'));
      expectNoPriceWords(kAgentOfflineKeptDraft, '草稿保留文案');
    });
  });

  group('步骤卡：没真办成的事不许亮成功态', () {
    test('本机自带的做法（内置手册，一个字没出网）绝不进绿色成功态', () {
      final truth = agentStepTruth(
        toolName: 'load_skill',
        ok: true,
        serverBacked: false,
        online: false,
      );
      expect(truth, AgentStepTruth.localOnly);
      expect(agentMayShowSuccess(truth), isFalse);
      expect(agentStepTruthLabel(truth), contains('本机自带'));
      expect(agentStepTruthLabel(truth), isNot(contains('办好了')),
          reason: '老板那句「不知所谓」：本机翻出一段文字，被渲染成"办好了"就是演');
    });

    test('只有"服务器回过话"这一档可以说办成；离线与失败一律不给成功态', () {
      expect(
        agentStepTruth(toolName: 'library.search', ok: true, serverBacked: true, online: true),
        AgentStepTruth.serverDone,
      );
      expect(agentMayShowSuccess(AgentStepTruth.serverDone), isTrue);
      for (final t in <AgentStepTruth>[
        AgentStepTruth.none,
        AgentStepTruth.working,
        AgentStepTruth.localOnly,
        AgentStepTruth.failed,
        AgentStepTruth.offline,
      ]) {
        expect(agentMayShowSuccess(t), isFalse, reason: '$t 不许亮成功态');
      }
      expect(agentStepTruthLabel(AgentStepTruth.failed), contains('没办成'));
      expect(agentStepTruthLabel(AgentStepTruth.offline), contains('没连上'));
    });

    test('拿不准就按"没背书"算：判据方向必须是自证，不是默认清白', () {
      expect(agentToolIsServerBacked('load_skill', remoteReached: true), isFalse);
      expect(agentToolIsServerBacked('knowledge.web_search', remoteReached: true), isTrue);
      expect(agentToolIsServerBacked('knowledge.web_search', remoteReached: false), isFalse,
          reason: '连不上时任何一步都不可能有服务器背书');
    });

    test('自我介绍不许冒充回答（真机那句"你好！我是 MusicBox 的创作助手…"）', () {
      expect(
        agentLooksLikeSelfIntro('你好！我是 MusicBox 的创作助手，可以陪你把脑子里那句模糊的想法，'
            '做成一首完整的歌。你可以直接跟我说一句话，比如：…'),
        isTrue,
      );
      expect(
        agentLooksLikeSelfIntro('就按这三条来：安静专注 / 纯音乐 / Lo-fi。'
            '我把任务单整理好了，你确认一下就开始。'),
        isFalse,
        reason: '正经干活的一句话不该被误杀',
      );
      expect(agentLooksLikeSelfIntro(''), isFalse);
      expect(agentLooksLikeSelfIntro(null), isFalse);
    });
  });

  group('引擎：断网那一轮什么都不许演', () {
    test('传输失败 = 零张卡 + 按 transport 收口 + 可读原因，绝不出现成功态', () async {
      final events = <AgentEvent>[];
      final dead = _DeadTransport();
      final runner = AgentRunner(
        transport: dead,
        registry: AgentToolRegistry(),
        onEvent: events.add,
      );

      final r = await runner.run(userText: '给我做一首深夜加班听的安静纯音乐');

      expect(dead.calls, 1, reason: '传输层自己会重试，循环层不该再叠一层');
      expect(r.stopReason, AgentStopReason.transport);
      expect(r.ok, isFalse, reason: '没办成就是没办成，不许报 ok');
      expect(r.transportError, isNotNull, reason: '原因要能上屏，也要能进审计');
      expect(r.steps, lessThanOrEqualTo(1),
          reason: '步数最多计到"发过一次请求"，一张活都没干成却报 steps>1 就是造过程');
      expect(r.newMessages, hasLength(1),
          reason: '断网这一轮除了用户那句话，历史里一个字都不许多 —— 留下一条"工具已回填"，'
              '下一回合模型就会以为自己刚才真办过事');
      expect(r.newMessages.single.role, AgentRole.user);
      expect(r.text, isNotEmpty, reason: '空收口 = 屏幕上什么都不出现，就是老板说的"跟卡死了一样"');
      expect(r.text, isNot(contains(_blame)), reason: '引擎自己也不许把故障说成用户没说清楚');
      expectNoPriceWords(r.text, '传输失败收口文案');

      final successCards = events.whereType<AgentToolFinished>().where((e) => e.ok).toList();
      expect(successCards, isEmpty, reason: '断网时一张"办好了"的卡都不许多出来');
      expect(events.whereType<AgentToolStarted>(), isEmpty,
          reason: '模型一个字都没回，界面却冒出一张卡 = 我们自己在造过程');
      final end = events.whereType<AgentTurnFinished>().last;
      expect(end.stopReason, AgentStopReason.transport);
      expect(end.text, isEmpty, reason: '空正文不许被当成答复贴进气泡（那是假客套的入口）');
    });
  });

  group('分码处置：服务端的实话必须原样到达用户', () {
    // 宿主侧 `_withLlmErrorMapping`（agent_bootstrap.dart）把 LLM 那一路的 ApiException 翻成
    // 带 code/status 的 AgentTransportException 之后，下面这几条分支才**第一次真的会走**
    // （以前引擎只会归成"连不上服务"，409/413/503 全是死分支）。它们一生效，
    // 我在服务端 AGENT_FAIL 里写的那几句实话才有人读 —— 所以这里逐码钉住。
    test('503 + 服务端那句实话：原样上屏，transportError 带着它，零张成功卡', () async {
      const serverSentence =
          '我们这边没拿到可用的答复 —— 是我们没问出东西来，不是你没说清楚。点「重试」，我再要一次。';
      final events = <AgentEvent>[];
      final runner = AgentRunner(
        transport: _ScriptedTransport(<Object>[
          const AgentTransportException('SERVICE_UNAVAILABLE', serverSentence, status: 503),
        ]),
        registry: AgentToolRegistry(),
        onEvent: events.add,
      );

      final r = await runner.run(userText: '来一首雨夜的歌');

      expect(r.ok, isFalse);
      expect(r.stopReason, AgentStopReason.transport);
      expect(r.transportError, serverSentence,
          reason: '服务端给的那句必须原样带出来，不许在端侧被泛化成"连不上服务"');
      expect(r.text, contains('重试'));
      expect(r.text, isNot(contains(_blame)));
      expectNoPriceWords(r.text, '503 收口文案');
      expect(events.whereType<AgentToolFinished>().where((e) => e.ok), isEmpty);
    });

    test('409 护栏不是故障：按护栏收口，不许混进"连不上"那一档', () async {
      final events = <AgentEvent>[];
      final runner = AgentRunner(
        transport: _ScriptedTransport(<Object>[
          const AgentTransportException('SESSION_BROKEN', '这个会话被用量护栏按住了', status: 409),
        ]),
        registry: AgentToolRegistry(),
        onEvent: events.add,
      );

      final r = await runner.run(userText: '来一首雨夜的歌');

      expect(r.ok, isFalse);
      expect(r.stopReason, isNot(AgentStopReason.transport),
          reason: '护栏是护栏、故障是故障：两回事在屏幕上必须长得不一样');
      expect(r.text, isNotEmpty);
      expect(r.text, isNot(contains('连不上')),
          reason: '把护栏说成断网，用户会去拔网线而不是去找运营放宽上限');
      expect(events.whereType<AgentToolFinished>().where((e) => e.ok), isEmpty);
    });

    test('403/404 灰度没开：给出路，不硬撑也不装故障', () async {
      final runner = AgentRunner(
        transport: _ScriptedTransport(<Object>[
          const AgentTransportException('NOT_FOUND', '接口不存在', status: 404),
        ]),
        registry: AgentToolRegistry(),
        onEvent: (_) {},
      );
      final r = await runner.run(userText: '来一首雨夜的歌');
      expect(r.ok, isFalse);
      expect(r.text, isNotEmpty);
      expectNoPriceWords(r.text, '灰度收口文案');
    });

    test('413 不原样重发：压缩上下文再试一次，而不是把红字丢给用户', () async {
      final dead = _ScriptedTransport(<Object>[
        const AgentTransportException('BAD_REQUEST', '单回合请求过大', status: 413),
        const AgentLlmReply(content: '就按这三条来：安静 / 纯音乐 / Lo-fi。'),
      ]);
      final runner = AgentRunner(
        transport: dead,
        registry: AgentToolRegistry(),
        onEvent: (_) {},
      );

      final r = await runner.run(userText: '来一首雨夜的歌');

      expect(dead.calls, 2, reason: '413 该压缩后重试一次；只发一次 = 直接把红字丢给用户');
      expect(r.ok, isTrue, reason: '压缩后成功了就是成功了，别因为第一次红了就报失败');
      expect(r.text, contains('三条'));
    });
  });

  group('状态三态：没探到 ≠ 能干活', () {
    test('ok=true 才说"可以开始"；没依据与连不上分别措辞', () {
      expect(agentStatusHeadline(ok: true, unverified: false, serverUrl: 'http://a:1'),
          contains('已连上'));
      final unverified =
          agentStatusHeadline(ok: false, unverified: true, serverUrl: 'http://a:1');
      expect(unverified, contains('还没探到'));
      expect(unverified, isNot(contains('挂了')),
          reason: '"没依据"不许被渲染成"服务死了"，那是另一种不诚实');
      final down = agentStatusHeadline(ok: false, unverified: false, serverUrl: 'http://a:1');
      expect(down, contains('连不上'));
      expect(down, contains('http://a:1'));
    });
  });
}
