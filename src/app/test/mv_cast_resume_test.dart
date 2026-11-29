// V51 · 向导必须认得已有项目（续作），且不许把歌名当角色名送进引擎（2026-11-29 真机抓到）
//
// 现场：小米13 上同一首歌再点「新 MV」→ 选曲 → 确认主演，只剩红条「该作品已有进行中的 MV
// 项目，请先取消或完成它」，屏幕上没有取消也没有进入的入口，用户当场卡死。
// 服务端已改为"同 work 把已有项目还给你（200 + existing:true）"，于是 App 这边必须接住：
// ① 已经有定妆照的项目**不许再派一次 cast**（那是白烧 10⚡ 与引擎，发起人反复强调过）；
// ② character.name 不许再塞歌名 —— 它是身份不是长相，服务端会把它拼进画面提示词，
//    模型只能把「中性 · 候选1」当字幕烧在定妆照左上角（两轮真机都复现）。
// 纪律：跑真 Notifier + provider 覆盖，断言打在"真发了几次 createJob / 真发出去的 body"上。
//
// 破坏控制（2026-11-29 补做，实测）：把 lib 两个文件回退到修复前，本文件 5 条里
// **⑥、⑥b、⑦ 三条红**（+2 −3），还原即全绿 —— 首轮提交消息只写了"⑥⑦ 红"，少报一条，
// 以这里为准。V51-⑨ 另测：把派发条件里的 changed 摘掉它当场红（+4 −1）。
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:musicbox/core/models.dart';
import 'package:musicbox/core/state.dart';
import 'package:musicbox/core/ws_client.dart';
import 'package:musicbox/features/mv/mv_api_client.dart';
import 'package:musicbox/features/mv/mv_state.dart';

Map<String, dynamic> projectMap({required List<Map> castImages}) => {
      'id': 'p1',
      'work_id': 'w1',
      'status': 'casting',
      'title': '中性 · 候选1',
      'characters': [
        {
          'id': 'c_char',
          'project_id': 'p1',
          'gender': 'f',
          'name': '女主角',
          'cast_images': castImages,
        }
      ],
    };

class _FakeMvApi extends Fake implements MvApiClient {
  _FakeMvApi({this.candidates = const []});
  final List<Map> candidates;
  bool existing = false;
  bool characterChanged = false;
  Map<String, dynamic>? lastCharacter;
  Object? lastResume;
  int createJobCalls = 0;

  @override
  dynamic noSuchMethod(Invocation inv) {
    switch (inv.memberName) {
      case #createProject:
        lastResume = inv.namedArguments[#resume];
        final named = inv.namedArguments[#character];
        lastCharacter =
            named is Map ? Map<String, dynamic>.from(named) : null;
        return Future<Map>.value({
          'project': projectMap(castImages: candidates),
          if (existing) 'existing': true,
          if (existing) 'character_changed': characterChanged,
        });
      case #project:
        return Future<Map>.value(projectMap(castImages: candidates));
      case #createJob:
        createJobCalls++;
        return Future<Map>.value({'job_id': 'j_new'});
      case #job:
        return Future<Job>.value(
            Job(id: 'j_new', type: 'cast_image', status: 'queued', progress: 0));
      default:
        return super.noSuchMethod(inv);
    }
  }
}

/// 私有：返回类型/参数含测试私有的 _FakeMvApi，暴露成公开 API 会被 analyze 判
/// library_private_types_in_public_api（真被 judged 过一次，别改回公开）。
Future<MvWizardNotifier> _mk(WidgetTester tester, _FakeMvApi api,
    {String title = '中性 · 候选1'}) async {
  final ws = WsClient(wsUrl: 'ws://127.0.0.1:1/ws', tokenProvider: () => null);
  final container = ProviderContainer(overrides: [
    mvApiClientProvider.overrideWithValue(api),
    wsClientProvider.overrideWithValue(ws),
  ]);
  addTearDown(ws.dispose);
  addTearDown(container.dispose);
  final n = container.read(mvWizardProvider('w1').notifier);
  n.setWork(Work.fromMap({'id': 'w1', 'title': title, 'status': 'done'}));
  n.setBrief('微醺夜色');
  n.setGender('f');
  n.setChannel('ai');
  return n;
}

void main() {
  group('V51 · 续作与角色名', () {
    testWidgets('V51-⑥ 发给服务端的 character 不许把歌名当角色名', (tester) async {
      final api = _FakeMvApi();
      final n = await _mk(tester, api);
      expect(await n.submitCast(), isTrue);
      final name = (api.lastCharacter ?? const {})['name']?.toString() ?? '';
      expect(name.contains('候选'), isFalse,
          reason: '歌名当角色名＝模型把它当字幕烧进定妆照（真机两轮复现「中选 · 候选1」）');
      expect(name.contains('中性'), isFalse,
          reason: '同上：名字里不许带作品标题字样');
    });

    testWidgets('V51-⑥b 确认主演必须带显式续作意图（不带＝会被 409 关在步②）', (tester) async {
      final api = _FakeMvApi();
      final n = await _mk(tester, api);
      expect(await n.submitCast(), isTrue);
      expect(api.lastResume, true,
          reason: '不带 resume 服务端照旧 409（那是 V13-⑩ 钉的幂等），死胡同就还在');
    });

    testWidgets('V51-⑦ 续作拿到已有候选的项目：跳定妆，但一次都不许多派 cast（不白烧 ⚡）',
        (tester) async {
      final api = _FakeMvApi(candidates: const [
        {'url': 'http://127.0.0.1/a.png', 'score': 0.7},
        {'url': 'http://127.0.0.1/b.png', 'score': 0.6},
        {'url': 'http://127.0.0.1/c.png', 'score': 0.5},
      ])
        ..existing = true;
      final n = await _mk(tester, api);
      expect(await n.submitCast(), isTrue,
          reason: '已有项目还被拦在步②＝真机上那条死胡同');
      expect(n.state.step, 2, reason: '必须直接落到定妆步，用户才看得见自己的三张候选');
      expect(n.state.submitError, isNull, reason: '续作不是错误，不许顶红条');
      expect(api.createJobCalls, 0,
          reason: '三张定妆照都还在，再派一组＝白烧 10⚡ 与引擎');
    });

    testWidgets('V51-⑨ 续作但这个人变了（性别/通道/创意）：旧候选不作数，必须重拍一组',
        (tester) async {
      // 存量三张是"另一个人"的脸，接着用＝定妆照与已确认的角色不是同一人，比空白更坏。
      final api = _FakeMvApi(candidates: const [
        {'url': 'http://127.0.0.1/a.png', 'score': 0.7},
        {'url': 'http://127.0.0.1/b.png', 'score': 0.6},
        {'url': 'http://127.0.0.1/c.png', 'score': 0.5},
      ])
        ..existing = true
        ..characterChanged = true;
      final n = await _mk(tester, api);
      expect(await n.submitCast(), isTrue);
      expect(api.createJobCalls, 1,
          reason: '人换了还不重派＝把上一个性别的脸当定妆照交出去，V49 那类错误换个门回来');
      expect(n.state.castJobId, 'j_new');
      expect(n.state.step, 2);
    });

    testWidgets('V51-⑧ 新建（还没有任何候选）必须照旧派一次 cast（不许被我改成不干活）',
        (tester) async {
      final api = _FakeMvApi();
      final n = await _mk(tester, api);
      expect(await n.submitCast(), isTrue);
      expect(api.createJobCalls, 1, reason: '首次确认主演必须真的发起定妆照任务');
      expect(n.state.castJobId, 'j_new', reason: '要拿到 job 句柄才盯得到终态');
      expect(n.state.step, 2);
    });
  });
}
