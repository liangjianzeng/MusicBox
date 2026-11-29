import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/api_client.dart';
import '../../core/models.dart';
import 'mv_api_client.dart';
import 'mv_list_state.dart';
import 'mv_models.dart';

export 'mv_list_state.dart';

/// MV 特性域状态：向导草稿 / 项目详情轮询
/// （API 客户端注入与列表侧状态见 mv_list_state.dart，经 export 统一入口）
/// 范式：Riverpod StateNotifier（全 App 统一）

// ---------- 向导草稿（六步 · 本地 StateNotifier，进程内续作） ----------
// 纪律：这是「本地草稿」，不是服务端存档 —— 页面随路由 pop 销毁、同一
// workId 再进向导时从 family 缓存恢复草稿，即「路由级 dispose-and-resume」；
// 杀 App 即清空，UI 不假装「已保存」。

class MvWizardState {
  const MvWizardState({
    required this.step,
    this.workId,
    this.work,
    this.brief,
    this.gender,
    this.channel, // upload|ai（双通道，发起人硬性要求并列露出）
    this.imagePath,
    this.imageName,
    this.imageId, // 上传成功后的服务端 image_id
    this.authorized = false, // 「本人或已获授权」勾选（真人通道必勾）
    this.uploadError,
    this.submitting = false,
    this.submitError,
    this.resuming = false,
    this.resumeError,
    this.project, // 提交成功后的项目（步③依赖）
    this.jobNote, // cast_image 派发结果如实记录（失败也不装成功）
    this.castJobId,
    this.castJobState,
    this.castJobError,
    this.videoJobId,
    this.videoJobState,
    this.videoJobError,
    this.lookConfirmed = false, // 步③帧格拍板已固化（门禁依据）
  });

  final int step; // 0..5 ↔ ①选曲 ②选角 ③定妆 ④剧本 ⑤开机 ⑥成片
  final String? workId;
  final Work? work;
  final String? brief; // 一句话创意
  final String? gender; // m|f
  final String? channel;
  final String? imagePath;
  final String? imageName;
  final String? imageId;
  final bool authorized;
  final String? uploadError;
  final bool submitting;
  final String? submitError;
  final bool resuming;
  final String? resumeError;
  final MvProject? project;
  final String? jobNote;
  // 派发出去的后台任务句柄（真源＝GET /v1/jobs/:id）。jobNote 只是文案，任务态必须能走到终态：
  // 定妆照任务失败曾让步③永久显示「定妆照任务已提交，等待出图」——castImages 永远为空 ⇒
  // 兜底文案永远命中 ⇒ busy 永远为 true，用户既看不到失败也点不到重试。
  final String? castJobId;
  final String? castJobState; // queued|leased|running|done|failed|canceled
  final String? castJobError; // 失败原因（服务端 error.message 原文，不许吞成"失败了"）
  final String? videoJobId;
  final String? videoJobState;
  final String? videoJobError;
  final bool lookConfirmed;

  bool get castJobFailed =>
      castJobId != null &&
      (castJobState == 'failed' || castJobState == 'canceled');
  bool get videoJobFailed =>
      videoJobId != null &&
      (videoJobState == 'failed' || videoJobState == 'canceled');
  /// 后台任务还在跑（未终态）——页面用它决定是否显示忙态，不许拿"没数据"当忙
  bool get castJobInFlight =>
      castJobId != null &&
      castJobState != 'done' &&
      castJobState != 'failed' &&
      castJobState != 'canceled';
  bool get videoJobInFlight =>
      videoJobId != null &&
      videoJobState != 'done' &&
      videoJobState != 'failed' &&
      videoJobState != 'canceled';

  bool get hasWork => workId != null;

  /// 步②确认门：真人通道 = 本地已选照 + 无校验错误 + 授权勾选 + 性别；
  /// AI 通道 = 性别。上传在提交时发生，imageId 不是进门条件。
  bool get castReady =>
      gender != null &&
      channel != null &&
      (channel == 'ai' ||
          (channel == 'upload' &&
              (imagePath ?? '').isNotEmpty &&
              (uploadError ?? '').isEmpty &&
              authorized));

  MvWizardState copyWith({
    int? step,
    String? workId,
    Work? work,
    String? brief,
    String? gender,
    String? channel,
    String? imagePath,
    String? imageName,
    String? imageId,
    bool? authorized,
    String? uploadError,
    bool clearUploadError = false,
    bool? submitting,
    String? submitError,
    bool clearSubmitError = false,
    bool? resuming,
    String? resumeError,
    bool clearResumeError = false,
    MvProject? project,
    String? jobNote,
    String? castJobId,
    String? castJobState,
    String? castJobError,
    String? videoJobId,
    String? videoJobState,
    String? videoJobError,
    bool clearJobNote = false,
    bool resetCastJob = false,
    bool resetVideoJob = false,
    bool? lookConfirmed,
  }) =>
      MvWizardState(
        step: step ?? this.step,
        workId: workId ?? this.workId,
        work: work ?? this.work,
        brief: brief ?? this.brief,
        gender: gender ?? this.gender,
        channel: channel ?? this.channel,
        imagePath: imagePath ?? this.imagePath,
        imageName: imageName ?? this.imageName,
        imageId: imageId ?? this.imageId,
        authorized: authorized ?? this.authorized,
        uploadError:
            clearUploadError ? null : (uploadError ?? this.uploadError),
        submitting: submitting ?? this.submitting,
        submitError:
            clearSubmitError ? null : (submitError ?? this.submitError),
        resuming: resuming ?? this.resuming,
        resumeError:
            clearResumeError ? null : (resumeError ?? this.resumeError),
        project: project ?? this.project,
        jobNote: clearJobNote ? null : (jobNote ?? this.jobNote),
        castJobId: resetCastJob ? null : (castJobId ?? this.castJobId),
        castJobState: resetCastJob ? null : (castJobState ?? this.castJobState),
        castJobError: resetCastJob ? null : (castJobError ?? this.castJobError),
        videoJobId: resetVideoJob ? null : (videoJobId ?? this.videoJobId),
        videoJobState: resetVideoJob ? null : (videoJobState ?? this.videoJobState),
        videoJobError: resetVideoJob ? null : (videoJobError ?? this.videoJobError),
        lookConfirmed: lookConfirmed ?? this.lookConfirmed,
      );
}

int mvWizardResumeStep(
  MvProject project, {
  required bool castConfirmed,
  required bool hasShots,
}) {
  if (!castConfirmed) return 2;
  if (!hasShots) return 3;
  return (project.previewUrl ?? '').isNotEmpty ||
          (project.estVer ?? '').isNotEmpty
      ? 4
      : 3;
}

class MvWizardNotifier extends StateNotifier<MvWizardState> {
  MvWizardNotifier(this._ref, this.workId)
      : super(MvWizardState(
            step: (workId ?? '').isNotEmpty ? 1 : 0,
            // 从曲库/详情进入：带上预选曲目 id（Work 对象在步①选中时补全）
            workId: (workId ?? '').isEmpty ? null : workId));

  final Ref _ref;
  final String? workId;

  MvApiClient get _api => _ref.read(mvApiClientProvider);

  void setWork(Work w) =>
      state = state.copyWith(workId: w.id, work: w, clearSubmitError: true);
  void setBrief(String? v) => state = state.copyWith(brief: v);
  void setGender(String g) => state = state.copyWith(gender: g);

  void setChannel(String? c) {
    // 切换通道：真人通道的草稿照保留在 imagePath，但 imageId 作废需重传
    state = state.copyWith(
      channel: c,
      imageId: null,
      clearUploadError: true,
      clearSubmitError: true,
    );
  }

  void pickedImage(String path) => state = state.copyWith(
        channel: 'upload',
        imagePath: path,
        imageName: path.split(RegExp(r'[/\\]')).last,
        imageId: null,
        clearUploadError: true,
        clearSubmitError: true,
      );

  void setAuthorized(bool v) => state = state.copyWith(authorized: v);

  /// 本地校验错误（照片格式/大小/授权），与提交错误分开呈现
  void setUploadErrorLocal(String? err) => state = err == null
      ? state.copyWith(clearUploadError: true)
      : state.copyWith(uploadError: err);

  void back() => state = state.copyWith(step: (state.step - 1).clamp(0, 5));
  void goTo(int s) => state = state.copyWith(step: s.clamp(0, 5));

  Future<bool> resumeProject(String projectId) async {
    if (state.resuming) return false;
    state = state.copyWith(resuming: true, clearResumeError: true);
    try {
      final detail = MvProjectDetail.fromMap(await _api.project(projectId));
      final project = detail.project;
      if (const {'ready', 'shooting', 'composing', 'failed', 'canceled'}
          .contains(project.status)) {
        throw ApiException(
          code: 'WRONG_STATE',
          message: '该项目已进入制作或结束状态，请返回「我的 MV」查看进度',
        );
      }
      final character =
          detail.characters.isEmpty ? null : detail.characters.first;
      state = MvWizardState(
        step: mvWizardResumeStep(
          project,
          castConfirmed: character?.confirmed ?? false,
          hasShots: detail.shots.isNotEmpty,
        ),
        workId: project.workId.isEmpty ? null : project.workId,
        brief: project.brief,
        gender: character?.gender,
        channel: character?.source,
        project: project,
        lookConfirmed: character?.confirmed ?? false,
      );
      return true;
    } on ApiException catch (e) {
      state = state.copyWith(resuming: false, resumeError: e.zh);
      return false;
    } catch (_) {
      state = state.copyWith(resuming: false, resumeError: '项目恢复失败，请重试');
      return false;
    }
  }

  /// 步②「确认主演，去定妆」：校验 →（真人通道）上传人像 → 建项目 → 派发定妆照任务。
  /// 任一步失败：如实呈现错误并停在原地，绝不伪造 project。
  Future<bool> submitCast() async {
    if (state.project != null) {
      state = state.copyWith(step: 2, clearSubmitError: true);
      return true;
    }
    if (state.workId == null) {
      state = state.copyWith(submitError: '先选一首已完成的歌');
      return false;
    }
    if (!state.castReady) {
      state = state.copyWith(
          submitError: state.channel == 'upload'
              ? '请选好照片、勾选「本人或已获授权」并选定性别'
              : '请选择主演性别与通道');
      return false;
    }
    state = state.copyWith(
        submitting: true, clearSubmitError: true, clearUploadError: true);
    try {
      String? imageId = state.imageId;
      if (state.channel == 'upload' && (imageId ?? '').isEmpty) {
        final path = state.imagePath ?? '';
        if (path.isEmpty) {
          state = state.copyWith(submitting: false, submitError: '请先选择照片');
          return false;
        }
        final uploaded = await _api.uploadImage(path);
        if (uploaded.isEmpty) {
          throw ApiException(code: 'INTERNAL', message: '照片上传未返回凭据，请重试');
        }
        imageId = uploaded;
        state = state.copyWith(imageId: uploaded);
      }
      final m = await _api.createProject(
        workId: state.workId!,
        brief: state.brief,
        resume: true, // 重进同一首歌＝续作，不许再被 409 关在步②
        character: {
          'gender': state.gender,
          'source': state.channel,
          if (imageId != null && imageId.isNotEmpty) 'image_id': imageId,
          // 曾经这里是 'name': state.work!.title —— 把歌名当角色名。名字是身份不是长相，
          // 服务端会把它拼进定妆画面提示词，真机两轮都把「中选 · 候选1」烧成候选照左上角的
          // 字幕。服务端缺省会落「女主角/男主角」，要起名由用户在定妆步自己起。
        },
      );
      final project = MvProject.fromMap((m['project'] as Map?) ?? m);
      if (project.id.isEmpty) {
        throw ApiException(code: 'INTERNAL', message: '项目创建异常，请重试');
      }
      // 续作：服务端对同 work 的在制片项不再 409，而是把项目原样还回来（existing:true）。
      // 这时若已有定妆照且这个人没变，**直接跳定妆接着挑，一次都不许多派** —— 再派一组＝白烧
      // 10⚡ 与引擎；反之身份/通道/创意变了（character_changed）或一张都没有，旧候选不作数，重拍。
      final existing = m['existing'] == true;
      final changed = m['character_changed'] == true;
      state = state.copyWith(submitting: false, project: project, step: 2);
      if (!existing || changed || !await _hasCastImages(project.id)) {
        // 派发定妆照任务（失败不吞：如实记录 jobNote，并**记下 job 句柄盯到终态**）
        await _dispatchCastImage(project.id);
      } else {
        state = state.copyWith(clearJobNote: true);
      }
      return true;
    } on ApiException catch (e) {
      state = state.copyWith(submitting: false, submitError: e.zh);
      return false;
    } catch (_) {
      state = state.copyWith(submitting: false, submitError: '提交失败，请稍后重试');
      return false;
    }
  }

  /// 这个项目是否已经有一组定妆照候选（续作时据此决定要不要重拍）。
  /// 查询失败按"没有"处理：宁可多拍一组，也不要让用户对着三张空白候选干瞪眼。
  Future<bool> _hasCastImages(String projectId) async {
    try {
      final d = await _api.project(projectId);
      for (final c in (d['characters'] as List? ?? const [])) {
        if (c is Map && (c['cast_images'] as List? ?? const []).isNotEmpty) return true;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  /// 派发定妆照任务并**盯到终态**：jobNote 只是过渡文案，页面呈现的真源是 castJobState。
  /// 失败原因来自服务端 error.message 原文，不吞、不改写成"失败了"三个字。
  Future<void> _dispatchCastImage(String projectId) async {
    try {
      final r = await _api.createJob(projectId, 'cast_image');
      final jid = (r['job_id'] ?? '').toString();
      // 注意：这里**不能**带 resetCastJob —— copyWith 里重置优先于赋值，会连刚拿到的
      // job 句柄一起清掉（写过一次，判词 V46-⑤ 当场抓到）。重置只发生在重试入口。
      state = state.copyWith(
        castJobId: jid.isEmpty ? null : jid,
        castJobState: jid.isEmpty ? null : 'queued',
        jobNote: '定妆照任务已提交，等待出图',
      );
    } on ApiException catch (e) {
      state = state.copyWith(
          resetCastJob: true, jobNote: '定妆照任务提交失败：${e.zh}');
    }
  }

  /// 步③「重拍定妆照」入口：只在失败/已取消终态下放行。
  /// 成功或在跑时重复派发＝白烧算力与额度，所以这里挡死，交回页面置灰。
  Future<String?> retryCastImage() async {
    final p = state.project;
    if (p == null) return '项目尚未创建，请先完成选曲与选角';
    if (state.lookConfirmed) return '定妆已拍板固化，无需重拍';
    if (state.castJobInFlight) return '定妆照任务仍在进行中，请稍候';
    state = state.copyWith(resetCastJob: true, clearJobNote: true);
    await _dispatchCastImage(p.id);
    return state.castJobId == null ? '定妆照任务发起失败，请重试' : null;
  }

  /// 步③轮询用：把派发过的后台任务同步到真源（GET /v1/jobs/:id）。
  /// 只打未终态的任务；已终态不再重复请求。**查询失败维持原状**——
  /// 把"我查不到"渲染成"任务失败了"是另一种撒谎。
  Future<void> syncJobs() async {
    await Future.wait([_syncOneJob(cast: true), _syncOneJob(cast: false)]);
  }

  Future<void> _syncOneJob({required bool cast}) async {
    final id = cast ? state.castJobId : state.videoJobId;
    final cur = cast ? state.castJobState : state.videoJobState;
    if (id == null || id.isEmpty) return;
    if (cur == 'done' || cur == 'failed' || cur == 'canceled') return;
    final Job j;
    try {
      j = await _api.job(id);
    } on ApiException {
      return;
    } catch (_) {
      return;
    }
    final reason = j.status == 'failed' ? _jobFailReason(j) : null;
    final note = _jobNoteFor(cast, j.status, reason);
    if (cast) {
      state = state.copyWith(
        castJobState: j.status,
        // 原因必须落到 castJobError：页面读它，只写 jobNote 的话失败文案会退化成
        // 「引擎未回报原因」，用户报障时什么都念不出来（V46-⑧ 渲染判词抓到的）。
        castJobError: reason,
        jobNote: note,
        clearJobNote: note == null,
      );
    } else {
      state = state.copyWith(
        videoJobState: j.status,
        videoJobError: reason,
        jobNote: note,
        clearJobNote: note == null,
      );
    }
  }

  static String? _jobNoteFor(bool cast, String status, String? reason) {
    final what = cast ? '定妆照' : '定妆视频';
    switch (status) {
      case 'failed':
        return '$what生成失败：${reason ?? '引擎未回报原因'}';
      case 'canceled':
        return '$what任务已取消，可重新发起。';
      case 'running':
      case 'leased':
        return '$what生成中…';
      case 'done':
        return null; // 交回数据驱动的文案（有图报图，有片报片）
      default:
        return '$what任务已提交，排队中';
    }
  }

  static String _jobFailReason(Job j) {
    final e = j.error;
    final code = (e?['code'] ?? '').toString().trim();
    final msg = (e?['message'] ?? '').toString().trim();
    if (code.isNotEmpty && msg.isNotEmpty) return '$code $msg';
    if (msg.isNotEmpty) return msg;
    if (code.isNotEmpty) return code;
    return '引擎未回报原因';
  }

  /// 步③帧格拍板固化：frame_sel 为 [{url,score,sel}]（契约 v2.1），
  /// 帧数据来自 GET detail 的 character.frames（executor 抽帧+评分回传）；
  /// 用户挑中的定妆照 url 一并提交（服务端固化为 viewRefs 身份真源）。
  /// 服务端未回帧时 UI 禁用本方法，这里再兜一层空数据，绝不空拍板。
  Future<bool> confirmCastFrames({
    required String castImageUrl,
    required List<Map<String, dynamic>> frameSel,
  }) async {
    final p = state.project;
    if (p == null || frameSel.isEmpty) return false;
    try {
      final d = await _api.project(p.id);
      final detail = MvProjectDetail.fromMap(d);
      if (detail.characters.isEmpty) return false;
      final c = detail.characters.first;
      final url =
          (castImageUrl.isNotEmpty ? castImageUrl : c.castImageUrl) ?? '';
      if (url.isEmpty) return false;
      await _api.confirmCast(
        projectId: p.id,
        characterId: c.id,
        castImageUrl: url,
        frameSel: frameSel,
      );
      state = state.copyWith(lookConfirmed: true);
      // 刷新详情让 confirmedAt 落到门禁判定
      await _ref
          .read(mvProjectDetailProvider(p.id).notifier)
          .refresh(quiet: true);
      return true;
    } on ApiException {
      return false;
    }
  }

  /// 步③「拍定妆视频」派发（cast_video 需已选定妆照 url；失败如实返回错误）。
  /// 同样记 job 句柄：约需 5 分钟是**预估**，真源是任务状态，失败必须能显出来并允许重拍。
  Future<String?> dispatchCastVideo(String castImageUrl) async {
    final p = state.project;
    if (p == null || castImageUrl.isEmpty) return '请先挑选定妆照';
    try {
      final r = await _api
          .createJob(p.id, 'cast_video', {'cast_image_url': castImageUrl});
      final jid = (r['job_id'] ?? '').toString();
      state = state.copyWith(
        videoJobId: jid.isEmpty ? null : jid,
        videoJobState: jid.isEmpty ? null : 'queued',
        jobNote: '定妆视频任务已提交，约需 5 分钟',
      );
      return null;
    } on ApiException catch (e) {
      return mvUserVisibleError(e);
    }
  }

  /// 步③「重拍定妆视频」：仅在失败/取消终态放行（同 retryCastImage 的白烧算力考量）
  Future<String?> retryCastVideo(String castImageUrl) async {
    if (state.videoJobInFlight) return '定妆视频任务仍在进行中，请稍候';
    state = state.copyWith(resetVideoJob: true, clearJobNote: true);
    return dispatchCastVideo(castImageUrl);
  }
}

/// family 键 = 起始 workId（从曲库/详情进入带作品；MV tab 进入为 null）
/// 不用 autoDispose：路由 pop 后草稿保留（dispose-and-resume），再进续作。
final mvWizardProvider =
    StateNotifierProvider.family<MvWizardNotifier, MvWizardState, String?>(
        (ref, key) => MvWizardNotifier(ref, key));

// ---------- 项目详情（进度页/定妆页轮询 + WSS mv.progress 加速） ----------

class MvDetailState {
  const MvDetailState({this.detail, this.loading = false, this.error});

  final MvProjectDetail? detail;
  final bool loading;
  final String? error;

  MvDetailState copyWith(
          {MvProjectDetail? detail,
          bool? loading,
          String? error,
          bool clearError = false}) =>
      MvDetailState(
          detail: detail ?? this.detail,
          loading: loading ?? this.loading,
          error: clearError ? null : (error ?? this.error));
}

/// 开机（boot）结果分类：UI 按 code 分支呈现诚实对话
class MvBootOutcome {
  MvBootOutcome(this.code, {this.message, this.charged = 0, this.jobs = 0});
  final String
      code; // OK|EST_STALE|NOT_READY|BUDGET_EXCEEDED|CREDITS_NOT_ENOUGH|ERR
  final String? message;
  final int charged;
  final int jobs;
  bool get ok => code == 'OK';
}

const _mvEditConflict = '剧本已被其他人修改，且与本次编辑冲突；请刷新后重试';

typedef _MvShotContent = ({
  String kind,
  double sec,
  String? desc,
  String? camera
});

_MvShotContent _mvShotContent(MvShot s) =>
    (kind: s.kind, sec: s.sec, desc: s.desc, camera: s.camera);

/// 把用户的一次镜卡编辑 rebase 到 CAS 拉回的最新剧本。
/// 只覆盖用户实际改过的字段；并发新增镜保留，同一字段同时被修改时明确冲突，
/// 绝不把旧的整份 script_json 重新盖回服务端。
({List<MvShot>? shots, String? error}) rebaseMvShotEdits({
  required List<MvShot> base,
  required List<MvShot> edited,
  required List<MvShot> fresh,
}) {
  final editedIds = edited.map((s) => s.id).toList();
  if (editedIds.any((id) => id.isEmpty) ||
      editedIds.toSet().length != editedIds.length) {
    return (shots: null, error: _mvEditConflict);
  }
  final baseById = {for (final s in base) s.id: s};
  final editedById = {for (final s in edited) s.id: s};
  final freshById = {for (final s in fresh) s.id: s};
  final merged = <MvShot>[];

  for (final e in edited) {
    final b = baseById[e.id];
    if (b == null) {
      // 当前编辑页一般不新增镜；若同 id 已被并发端新增，不能拿本地旧定义覆盖。
      if (freshById.containsKey(e.id)) {
        return (shots: null, error: _mvEditConflict);
      }
      merged.add(e);
      continue;
    }
    final server = freshById[e.id];
    if (server == null) {
      // 服务端已删：用户没改内容就接受删除；改了则不能把旧镜凭空恢复。
      if (_mvShotContent(b) != _mvShotContent(e)) {
        return (shots: null, error: _mvEditConflict);
      }
      continue;
    }
    final bc = _mvShotContent(b);
    final ec = _mvShotContent(e);
    final sc = _mvShotContent(server);
    if ((bc.kind != ec.kind && sc.kind != bc.kind && ec.kind != sc.kind) ||
        (bc.sec != ec.sec && sc.sec != bc.sec && ec.sec != sc.sec) ||
        (bc.desc != ec.desc && sc.desc != bc.desc && ec.desc != sc.desc) ||
        (bc.camera != ec.camera &&
            sc.camera != bc.camera &&
            ec.camera != sc.camera)) {
      return (shots: null, error: _mvEditConflict);
    }
    merged.add(server.copyWith(
      kind: bc.kind != ec.kind ? ec.kind : null,
      sec: bc.sec != ec.sec ? ec.sec : null,
      desc: bc.desc != ec.desc ? ec.desc : null,
      camera: bc.camera != ec.camera ? ec.camera : null,
    ));
  }

  for (final s in fresh) {
    if (!baseById.containsKey(s.id) && !editedById.containsKey(s.id)) {
      merged.add(s); // CAS 期间其他端新增的镜头，按最新顺序追加保留
    }
  }
  return (
    shots: [
      for (var i = 0; i < merged.length; i++) merged[i].copyWith(seq: i + 1),
    ],
    error: null,
  );
}

class MvProjectDetailNotifier extends StateNotifier<MvDetailState> {
  MvProjectDetailNotifier(this._ref, this.projectId)
      : super(const MvDetailState());
  final Ref _ref;
  final String projectId;

  MvApiClient get _api => _ref.read(mvApiClientProvider);

  int _requestSeq = 0;
  Future<void>? _inFlight;
  bool _refreshQueued = false;

  // 本地镜卡编辑覆盖层：请求发出即乐观呈现；服务端确认前，轮询/WSS
  // 的旧快照只能合并运行态，不能把用户更新的词、景别或顺序覆盖回去。
  int _editRevision = 0;
  bool _pendingEdit = false;

  /// 同一 project 的在飞请求合并；轮询与 WSS 同时到达只发一次 REST，
  /// 并在本次完成后补一次最新刷新。每次响应带序号，旧响应一律丢弃。
  Future<void> refresh({bool quiet = false}) {
    if (!quiet) state = state.copyWith(loading: true, clearError: true);
    final active = _inFlight;
    if (active != null) {
      _refreshQueued = true;
      return active;
    }
    return _startRefresh(quiet: quiet);
  }

  Future<void> _startRefresh({required bool quiet}) {
    final seq = ++_requestSeq;
    final flight = Completer<void>();
    _inFlight = flight.future;
    unawaited(_performRefresh(seq, quiet, flight));
    return flight.future;
  }

  Future<void> _performRefresh(
      int seq, bool quiet, Completer<void> flight) async {
    try {
      final m = await _api.project(projectId);
      if (!mounted || seq != _requestSeq) return;
      _applyRemote(MvProjectDetail.fromMap(m));
    } on ApiException catch (e) {
      if (!mounted || seq != _requestSeq) return;
      if (!quiet || state.detail == null) {
        state = state.copyWith(loading: false, error: mvUserVisibleError(e));
      }
    } catch (_) {
      if (!mounted || seq != _requestSeq) return;
      if (!quiet || state.detail == null) {
        state = state.copyWith(loading: false, error: '加载失败，请重试');
      }
    } finally {
      if (!flight.isCompleted) flight.complete();
      _inFlight = null;
      final queued = _refreshQueued;
      _refreshQueued = false;
      if (queued && mounted) {
        scheduleMicrotask(() {
          if (mounted) unawaited(_startRefresh(quiet: true));
        });
      }
    }
  }

  void _applyRemote(MvProjectDetail remote) {
    final current = state.detail;
    if (_pendingEdit && current != null) {
      // PATCH 尚未成功：旧快照只合并运行态，不能覆盖用户编辑。
      final remoteById = {for (final shot in remote.shots) shot.id: shot};
      final merged = <MvShot>[
        for (final local in current.shots)
          if (remoteById[local.id] case final server?)
            server.copyWith(
              seq: local.seq,
              kind: local.kind,
              sec: local.sec,
              desc: local.desc,
              camera: local.camera,
            )
          else
            local,
      ];
      state = MvDetailState(
        detail: current.copyWith(
          project: current.project.scriptVer >= remote.project.scriptVer
              ? current.project
              : remote.project,
          shots: merged,
        ),
      );
      return;
    }
    state = MvDetailState(detail: remote);
  }

  /// CAS 失配时需要强制取一次最新真源；序号递增会让先前轮询响应失效。
  Future<MvProjectDetail?> _fetchForCas() async {
    final seq = ++_requestSeq;
    final m = await _api.project(projectId);
    if (!mounted || seq != _requestSeq) return null;
    final fresh = MvProjectDetail.fromMap(m);
    _applyRemote(fresh);
    return fresh;
  }

  /// 确认前水合服务端确认凭据。助手发票响应刻意不含 ver/hash，必须读
  /// GET detail 的 pending tickets；查不到或仍缺字段都明确失败，不伪造。
  Future<({MvTicket? ticket, String? error})> _hydrateTicket(
      MvTicket ticket) async {
    if ((ticket.ver ?? '').isNotEmpty && (ticket.hash ?? '').isNotEmpty) {
      return (ticket: ticket, error: null);
    }
    try {
      final detail = MvProjectDetail.fromMap(await _api.project(projectId));
      final pending = detail.tickets
          .where((t) => t.id == ticket.id && t.status == 'pending');
      if (pending.isEmpty) {
        return (
          ticket: null,
          error: '这张票已失效（过期或已处理），未执行任何操作',
        );
      }
      final hydrated = pending.single;
      if ((hydrated.ver ?? '').isEmpty || (hydrated.hash ?? '').isEmpty) {
        return (
          ticket: null,
          error: '确认票凭据不完整，请刷新后重试；未执行任何操作',
        );
      }
      return (ticket: hydrated, error: null);
    } on ApiException catch (e) {
      return (ticket: null, error: mvUserVisibleError(e));
    } catch (_) {
      return (ticket: null, error: '确认票加载失败，请刷新后重试');
    }
  }

  // ---------- wave-3 动作（全部经 MvApiClient；错误如实返回，不伪造成功） ----------

  /// 派单（jobs）：cast_image/cast_video/storyboard/preview/shoot/compose
  Future<(bool ok, String? err, int charged)> dispatchJob(String type,
      [Map<String, dynamic>? params]) async {
    try {
      final r = await _api.createJob(projectId, type, params);
      final charged = r['credits_charged'];
      return (true, null, charged is num ? charged.toInt() : 0);
    } on ApiException catch (e) {
      return (false, mvUserVisibleError(e), 0);
    }
  }

  /// 免费样片（首免/重出 5⚡，服务端判定）
  Future<(bool ok, String? err, int charged)> requestPreview() async {
    try {
      final r = await _api.requestPreview(projectId);
      final charged = r['credits_charged'];
      return (true, null, charged is num ? charged.toInt() : 0);
    } on ApiException catch (e) {
      return (false, mvUserVisibleError(e), 0);
    }
  }

  /// ver CAS 通用：409 STALE → 取新 ver 重试一次，二次失败如实返回。
  /// 镜卡编辑额外提供 rebase 回调，避免把陈旧全量 payload 覆盖到新版本。
  Future<({String? err, int? usedVer})> _casPatch(
    Future<void> Function(int ver) call, {
    void Function(int freshVer)? onFreshVersion,
    Future<String?> Function(MvProjectDetail fresh)? rebuildOnStale,
  }) async {
    final ver = state.detail?.project.scriptVer ?? 1;
    try {
      await call(ver);
      return (err: null, usedVer: ver);
    } on ApiException catch (e) {
      if (e.code != 'STALE') return (err: mvUserVisibleError(e), usedVer: null);
      try {
        final fresh = await _fetchForCas();
        if (fresh == null) return (err: '项目状态已变化，请重试', usedVer: null);
        final nextVer = fresh.project.scriptVer;
        final rebuildError = await rebuildOnStale?.call(fresh);
        if (rebuildError != null) return (err: rebuildError, usedVer: null);
        onFreshVersion?.call(nextVer);
        await call(nextVer);
        return (err: null, usedVer: nextVer);
      } on ApiException catch (e2) {
        return (err: mvUserVisibleError(e2), usedVer: null);
      } catch (_) {
        return (err: '项目状态已变化，请刷新后重试', usedVer: null);
      }
    }
  }

  /// 镜卡编辑（步④长按：改词/删镜/调序/景别）→ PATCH script_json（ver CAS）。
  /// 请求发出即乐观合并；失败回滚本地编辑，轮询始终不能覆盖更新的本地版本。
  Future<String?> editScript(List<MvShot> edited) async {
    if (edited.isEmpty) return '至少保留一个镜头';
    if (_pendingEdit) return '上一处修改还在保存，请稍候';
    final old = state.detail;
    if (old == null) return '剧本数据尚未加载';
    var scriptJson = <String, dynamic>{
      'shots': edited.map((s) => s.toScriptShot()).toList(),
    };
    var rollbackShots = old.shots;
    var rollbackProject = old.project;
    final revision = ++_editRevision;
    _pendingEdit = true;

    final byId = {for (final s in old.shots) s.id: s};
    final merged = <MvShot>[];
    for (final e in edited) {
      final base = byId[e.id];
      merged.add(base == null
          ? e
          : base.copyWith(
              seq: e.seq,
              kind: e.kind,
              sec: e.sec,
              desc: e.desc,
              camera: e.camera));
    }
    state = state.copyWith(
      detail: old.copyWith(shots: merged),
      loading: false,
      clearError: true,
    );

    Map? patchResponse;
    final (:err, :usedVer) = await _casPatch(
      (ver) async {
        patchResponse = await _api.patchProject(projectId,
            ver: ver, scriptJson: scriptJson);
      },
      rebuildOnStale: (fresh) async {
        // 即使 rebase 冲突，回滚也应落在刚拉取的新鲜剧本，而不是旧快照。
        rollbackShots = fresh.shots;
        rollbackProject = fresh.project;
        final rebased = rebaseMvShotEdits(
          base: old.shots,
          edited: edited,
          fresh: fresh.shots,
        );
        final shots = rebased.shots;
        if (rebased.error != null || shots == null) {
          return rebased.error ?? _mvEditConflict;
        }
        scriptJson = <String, dynamic>{
          'shots': shots.map((s) => s.toScriptShot()).toList(),
        };
        if (mounted && revision == _editRevision) {
          state = state.copyWith(
            detail: state.detail?.copyWith(
              project: fresh.project,
              shots: shots,
            ),
          );
        }
        return null;
      },
    );
    if (!mounted) return err;
    if (err != null) {
      if (revision == _editRevision) {
        _pendingEdit = false;
        final current = state.detail;
        state = state.copyWith(
          detail: current?.copyWith(
            project: rollbackProject,
            shots: rollbackShots,
          ),
        );
      }
      return err;
    }
    if (revision != _editRevision || usedVer == null) return err;
    // PATCH 已成功即结束覆盖层；随后 GET 刷新失败也不能把编辑永久锁死。
    _pendingEdit = false;
    final responseProject = patchResponse?['project'];
    final serverVer = responseProject is Map
        ? MvProject.fromMap(responseProject).scriptVer
        : usedVer + 1;
    state = state.copyWith(
      detail: state.detail?.copyWith(
        project: state.detail!.project.copyWithScriptVer(serverVer),
      ),
    );
    await refresh(quiet: true);
    return null;
  }

  /// 开机开拍（boot{est_ver}）：错误码原样分类返回，UI 负责诚实对话
  Future<MvBootOutcome> boot(String estVer) async {
    if (estVer.isEmpty) {
      return MvBootOutcome('NOT_READY', message: '样片或开机信息尚未就绪，请先出样片');
    }
    try {
      final r = await _api.bootProject(projectId, estVer);
      final charged = r['credits_charged'];
      final jobs = (r['jobs'] as List? ?? const []);
      await refresh(quiet: true);
      return MvBootOutcome('OK',
          charged: charged is num ? charged.toInt() : 0, jobs: jobs.length);
    } on ApiException catch (e) {
      const known = {
        'EST_STALE',
        'NOT_READY',
        'BUDGET_EXCEEDED',
        'CREDITS_NOT_ENOUGH'
      };
      await refresh(quiet: true); // 状态可能已变（如 paused），如实刷新
      return MvBootOutcome(known.contains(e.code) ? e.code : 'ERR',
          message: e.zh);
    }
  }

  /// 单镜返工（重拍 reshoot / 对口型 resync）；chips 诊断链 reason 过禁词净化
  Future<(bool ok, String? err, int charged)> shotJob(
      String shotId, String type, String? reason) async {
    try {
      final r = await _api.shotJob(shotId,
          type: type, reason: reason == null ? null : mvHuman(reason));
      final charged = r['credits_charged'];
      await refresh(quiet: true);
      return (true, null, charged is num ? charged.toInt() : 0);
    } on ApiException catch (e) {
      return (false, mvUserVisibleError(e), 0);
    }
  }

  /// 「让它改改」：409 NOT_READY → notReady=true，UI 退回手动编辑（不装忙）
  Future<(MvSuggest? suggest, String? err, bool notReady)> suggestScript(
      String note) async {
    try {
      final r = await _api.suggestScript(projectId, note);
      final s = (r['suggest'] as Map?);
      if (s == null) {
        return (null, '编剧没给出可用的建议，请稍后再试', false);
      }
      return (MvSuggest.fromMap(s), null, false);
    } on ApiException catch (e) {
      if (e.code == 'NOT_READY') return (null, e.zh, true);
      return (null, mvUserVisibleError(e), false);
    }
  }

  /// 采纳建议（suggest/apply，ver CAS + STALE retry-once）
  Future<String?> applySuggest(MvSuggest s) async {
    final result =
        await _casPatch((ver) => _api.applySuggest(projectId, s.id, ver));
    if (result.err == null) await refresh(quiet: true);
    return result.err;
  }

  /// 项目取消：返回退款积分（未拍镜全额退，账本核算如实呈现）
  Future<(int? refunded, String? err)> cancel() async {
    try {
      final r = await _api.cancelProject(projectId);
      await refresh(quiet: true);
      return (r, null);
    } on ApiException catch (e) {
      return (null, mvUserVisibleError(e));
    }
  }

  /// 确认票拍板（通告板与助手共用）：批准 true / 拒绝 false。
  /// 批准前若发票响应缺 ver/hash，先从 GET detail 水合；任何失败都明确返回。
  Future<String?> resolveTicket(String ticketId, bool approve,
      {String? ver, String? hash}) async {
    if (ticketId.trim().isEmpty) return '确认票信息不完整，未执行任何操作';
    try {
      if (approve) {
        final hydrated = await _hydrateTicket(MvTicket(
          id: ticketId,
          action: '',
          status: 'pending',
          ver: ver,
          hash: hash,
        ));
        if (hydrated.error != null || hydrated.ticket == null) {
          return hydrated.error ?? '确认票加载失败，未执行任何操作';
        }
        final t = hydrated.ticket!;
        await _api.confirmTicket(t.id, ver: t.ver, hash: t.hash);
      } else {
        await _api.denyTicket(ticketId);
      }
      await refresh(quiet: true);
      return null;
    } on ApiException catch (e) {
      if (e.code == 'NOT_FOUND') return '这张票已失效（过期或已处理），未执行任何操作';
      return mvUserVisibleError(e);
    } catch (_) {
      return '确认票处理失败，请刷新后重试';
    }
  }

  /// 人工调高预算（v2.11：paused 唯一恢复通道，ver CAS）
  Future<String?> raiseBudget(int newBudget) async {
    final result = await _casPatch((ver) =>
        _api.patchProject(projectId, ver: ver, budgetCredits: newBudget));
    if (result.err == null) await refresh(quiet: true);
    return result.err;
  }
}

final mvProjectDetailProvider = StateNotifierProvider.autoDispose
    .family<MvProjectDetailNotifier, MvDetailState, String>(
        (ref, id) => MvProjectDetailNotifier(ref, id)..refresh());

// ---------- 制片助手（bottom-sheet；D11 灰度：可见性服务端下发优先） ----------
// 治理纪律：拍板权在人 —— 助手只引路；昂贵动作走确认票；LLM 离线/端点未
// 上线（MV_NOT_READY）→ 规则助手模式横幅 + 快捷指令，绝不伪造回复。

class MvChatMsg {
  MvChatMsg({
    required this.role, // user|ai|sys
    required this.text,
    this.ticket,
    this.ticketHandled = false, // 已批准/拒绝（防一票多点）
    this.adoptableSuggestId, // 挂「采纳」按钮的建议草稿 id
    this.adoptableSummary,
  });

  final String role;
  final String text;
  final MvTicket? ticket;
  final bool ticketHandled;
  final String? adoptableSuggestId;
  final String? adoptableSummary;

  MvChatMsg copyWith({bool? ticketHandled}) => MvChatMsg(
        role: role,
        text: text,
        ticket: ticket,
        ticketHandled: ticketHandled ?? this.ticketHandled,
        adoptableSuggestId: adoptableSuggestId,
        adoptableSummary: adoptableSummary,
      );
}

class MvAssistantState {
  const MvAssistantState({
    this.sessionId,
    this.messages = const [],
    this.sending = false,
    this.rulesMode = false, // AI 对话不可用 → 规则助手模式
    this.error,
  });

  final String? sessionId;
  final List<MvChatMsg> messages;
  final bool sending;
  final bool rulesMode;
  final String? error;

  MvAssistantState copyWith({
    String? sessionId,
    List<MvChatMsg>? messages,
    bool? sending,
    bool? rulesMode,
    String? error,
    bool clearError = false,
  }) =>
      MvAssistantState(
        sessionId: sessionId ?? this.sessionId,
        messages: messages ?? this.messages,
        sending: sending ?? this.sending,
        rulesMode: rulesMode ?? this.rulesMode,
        error: clearError ? null : (error ?? this.error),
      );
}

class MvAssistantNotifier extends StateNotifier<MvAssistantState> {
  MvAssistantNotifier(this._ref, this.projectId)
      : super(const MvAssistantState());

  final Ref _ref;
  final String projectId;

  MvApiClient get _api => _ref.read(mvApiClientProvider);

  void _push(MvChatMsg m) =>
      state = state.copyWith(messages: [...state.messages, m]);

  /// 发送对话消息：MV_NOT_READY / chat-off → 规则模式 + 诚实横幅
  Future<void> send(String text,
      {List<Map<String, dynamic>> chips = const []}) async {
    final t = text.trim();
    if (t.isEmpty || state.sending) return;
    _push(MvChatMsg(role: 'user', text: t));
    state = state.copyWith(sending: true, clearError: true);
    try {
      final r = await _api.assistantMessages(
        sessionId: state.sessionId,
        text: t,
        chips: chips.isEmpty
            ? [
                {'type': 'project', 'id': projectId},
              ]
            : chips,
      );
      final sid = r['session_id']?.toString();
      if (sid != null && sid.isNotEmpty) {
        state = state.copyWith(sessionId: sid);
      }
      state = state.copyWith(sending: false, rulesMode: false);
      final ticket = (r['ticket'] as Map?);
      if (ticket != null) {
        // 昂贵动作 → 确认票（话术永远是「票已发出」，不是「已完成」）
        _push(MvChatMsg(
            role: 'ai',
            text: mvHuman('${r['reply'] ?? '确认票已发出，请在下方票面拍板。'}'),
            ticket: MvTicket.fromMap(ticket)));
        return;
      }
      final clarify = r['clarify']?.toString();
      final reply = r['reply']?.toString();
      _push(MvChatMsg(
          role: 'ai',
          text: mvHuman((clarify ?? reply ?? '').trim().isEmpty
              ? '（服务端助手未返回内容，请换个说法再试）'
              : (clarify ?? reply)!)));
    } on ApiException catch (e) {
      state = state.copyWith(sending: false);
      if (e.code == 'MV_NOT_READY') {
        if (!state.rulesMode) {
          _push(MvChatMsg(
              role: 'sys',
              text: 'AI 对话助手尚未启用——当前为规则助手模式，可用下方快捷指令，'
                  '主流程不受影响。'));
        }
        state = state.copyWith(rulesMode: true);
        return;
      }
      state = state.copyWith(error: mvUserVisibleError(e));
      _push(MvChatMsg(role: 'sys', text: mvUserVisibleError(e)));
    }
  }

  /// 规则模式快捷指令：基调建议 / 让它改改 / 运动改写 → 命中既有 suggest 端点
  /// （建议只挂草稿；成功给「采纳」按钮，apply 才 ver++；NOT_READY 如实告知）
  Future<void> quickSuggest(String note, String label) async {
    if (state.sending) return;
    _push(MvChatMsg(role: 'user', text: '【$label】'));
    state = state.copyWith(sending: true, clearError: true);
    try {
      final r = await _api.suggestScript(projectId, note);
      state = state.copyWith(sending: false);
      final s = (r['suggest'] as Map?);
      if (s == null) {
        _push(MvChatMsg(role: 'ai', text: '编剧这次没给出可用建议，可继续手动编辑镜卡。'));
        return;
      }
      final sg = MvSuggest.fromMap(s);
      _push(MvChatMsg(
        role: 'ai',
        text: '【$label】${mvHuman(sg.summary ?? '已按你的诉求改了一版（AI 编剧建议）。')}',
        adoptableSuggestId: sg.id,
        adoptableSummary: sg.summary,
      ));
    } on ApiException catch (e) {
      state = state.copyWith(sending: false);
      _push(MvChatMsg(
          role: 'sys',
          text: e.code == 'NOT_READY'
              ? 'AI 编剧暂不可用（后台未就绪），已退回手动编辑——不装忙。'
              : mvUserVisibleError(e)));
    }
  }

  /// 基调建议（契约 v2.22 /tone）：LLM 优先、词典兜底，只读建议、摘要成一句
  Future<void> quickTone() async {
    if (state.sending) return;
    _push(MvChatMsg(role: 'user', text: '【基调建议】'));
    state = state.copyWith(sending: true, clearError: true);
    try {
      final r = await _api.tone(projectId);
      state = state.copyWith(sending: false);
      final ts = (r['tone_suggest'] as Map?);
      final opts =
          (ts?['options'] as List? ?? const []).whereType<Map>().toList();
      final mode = ((r['assist'] as Map?)?['mode'])?.toString();
      if (opts.isEmpty) {
        _push(MvChatMsg(role: 'ai', text: '这次没给出基调建议，稍后再试或手动定基调。'));
        return;
      }
      final lines = opts.map((o) {
        final tags = (o['mood_tags'] as List? ?? const [])
            .map((e) => '$e')
            .where((e) => e.isNotEmpty)
            .join('/');
        final bpm = o['bpm'];
        final key = '${o['key_hint'] ?? ''}';
        final reason = mvHuman('${o['reason'] ?? ''}');
        final parts = <String>[
          if (tags.isNotEmpty) tags,
          if (bpm != null) '$bpm BPM',
          if (key.isNotEmpty) key,
        ];
        return '· ${parts.join(' · ')}'
            '${reason.isNotEmpty ? ' —— $reason' : ''}';
      }).join('\n');
      _push(MvChatMsg(
          role: 'ai',
          text: '画面基调建议（${mode == 'llm' ? 'AI 监制' : '智能推荐'}）：\n$lines'));
    } on ApiException catch (e) {
      state = state.copyWith(sending: false);
      _push(MvChatMsg(role: 'sys', text: mvUserVisibleError(e)));
    }
  }

  /// 运动改写（契约 v2.22「动作不对」重拍通道）：只走助手确认票，
  /// 批准后服务端才执行运动改写与重拍；这里绝不直接扣费派单。
  Future<void> quickMotion(String? shotId) async {
    if (state.sending) return;
    if (shotId == null || shotId.isEmpty) {
      _push(MvChatMsg(role: 'sys', text: '运动改写针对具体某镜：请在镜头清单里长按这镜，选「运动改写」。'));
      return;
    }
    _push(MvChatMsg(role: 'user', text: '【运动改写】'));
    state = state.copyWith(sending: true, clearError: true);
    try {
      final r = await _api.assistantMessages(
        sessionId: state.sessionId,
        text: '请重拍这一镜，因为动作不对',
        chips: [
          {'type': 'project', 'id': projectId},
          {'type': 'shot', 'id': shotId},
        ],
      );
      final sid = r['session_id']?.toString();
      state = state.copyWith(
        sending: false,
        sessionId: sid == null || sid.isEmpty ? null : sid,
      );
      final ticket = r['ticket'] as Map?;
      if (ticket == null) {
        _push(MvChatMsg(
            role: 'ai',
            text: mvHuman(
                (r['clarify'] ?? r['reply'] ?? '').toString().trim().isEmpty
                    ? '这次没有生成确认票，未执行重拍；请刷新后重试'
                    : (r['clarify'] ?? r['reply']).toString())));
        return;
      }
      _push(MvChatMsg(
        role: 'ai',
        text: '运动改写确认票已发出，批准后剧组才会执行。'
            '若服务端幂等命中，本次不会重复执行。',
        ticket: MvTicket.fromMap(ticket),
      ));
    } on ApiException catch (e) {
      state = state.copyWith(sending: false);
      _push(MvChatMsg(role: 'sys', text: mvUserVisibleError(e)));
    }
  }

  /// 采纳挂起的建议草稿（ver CAS：失配如实提示后重试，不静默）
  Future<void> adoptSuggest(String suggestId) async {
    if (state.sending) return;
    state = state.copyWith(sending: true);
    final n = _ref.read(mvProjectDetailProvider(projectId).notifier);
    String? err;
    try {
      final r =
          await _api.applySuggest(projectId, suggestId, await _currentVer(n));
      final p = r['project'] as Map?;
      err = p == null ? '采纳未生效，请稍后再试' : null;
    } on ApiException catch (e) {
      if (e.code == 'STALE') {
        // 版本过期：取新 ver 重试一次（与步④同纪律）
        try {
          final fresh = await _api.project(projectId);
          final ver = MvProjectDetail.fromMap(fresh).project.scriptVer;
          final r = await _api.applySuggest(projectId, suggestId, ver);
          err = (r['project'] as Map?) == null ? '采纳未生效，请重试' : null;
        } on ApiException catch (e2) {
          err = mvUserVisibleError(e2);
        }
      } else {
        err = mvUserVisibleError(e);
      }
    }
    await n.refresh(quiet: true);
    state = state.copyWith(sending: false);
    _push(MvChatMsg(
        role: 'sys', text: err == null ? '已采纳这版建议并同步到剧本。' : '采纳失败：$err'));
  }

  Future<int> _currentVer(MvProjectDetailNotifier n) async {
    final d = n.state.detail;
    if (d != null) return d.project.scriptVer;
    final m = await _api.project(projectId);
    return MvProjectDetail.fromMap(m).project.scriptVer;
  }

  /// 确认票拍板（批准）：TTL/一票一次由服务端硬门；缺凭据时先水合，
  /// 加载/确认失败均明确呈现并恢复按钮，绝不静默返回。
  Future<void> approveTicket(MvChatMsg msg) async {
    final t = msg.ticket;
    if (t == null || t.id.trim().isEmpty) {
      _push(MvChatMsg(role: 'sys', text: '确认票信息不完整，未执行任何操作。'));
      return;
    }
    if (t.status != 'pending') {
      _push(MvChatMsg(role: 'sys', text: '这张票已处理或失效，未执行任何操作。'));
      return;
    }
    if (msg.ticketHandled) {
      _push(MvChatMsg(role: 'sys', text: '这张票正在处理，请稍候。'));
      return;
    }
    _replaceTicket(msg, msg.copyWith(ticketHandled: true));
    final err = await _ref
        .read(mvProjectDetailProvider(projectId).notifier)
        .resolveTicket(t.id, true, ver: t.ver, hash: t.hash);
    if (err == null) {
      _push(MvChatMsg(role: 'sys', text: '票已批准，剧组开始执行。'));
    } else {
      _setTicketHandled(t.id, false);
      _push(MvChatMsg(role: 'sys', text: '批准失败：$err'));
    }
  }

  /// 确认票拒绝：失败明确呈现并允许重试。
  Future<void> denyTicket(MvChatMsg msg) async {
    final t = msg.ticket;
    if (t == null || t.id.trim().isEmpty) {
      _push(MvChatMsg(role: 'sys', text: '确认票信息不完整，未执行任何操作。'));
      return;
    }
    if (t.status != 'pending') {
      _push(MvChatMsg(role: 'sys', text: '这张票已处理或失效，未执行任何操作。'));
      return;
    }
    if (msg.ticketHandled) {
      _push(MvChatMsg(role: 'sys', text: '这张票正在处理，请稍候。'));
      return;
    }
    _replaceTicket(msg, msg.copyWith(ticketHandled: true));
    final err = await _ref
        .read(mvProjectDetailProvider(projectId).notifier)
        .resolveTicket(t.id, false);
    if (err == null) {
      _push(MvChatMsg(role: 'sys', text: '已拒绝这张票，未执行任何操作。'));
    } else {
      _setTicketHandled(t.id, false);
      _push(MvChatMsg(role: 'sys', text: '拒绝失败：$err'));
    }
  }

  void _replaceTicket(MvChatMsg old, MvChatMsg next) {
    final list = [...state.messages];
    final i = list.indexOf(old);
    if (i >= 0) list[i] = next;
    state = state.copyWith(messages: list);
  }

  void _setTicketHandled(String ticketId, bool handled) {
    state = state.copyWith(messages: [
      for (final m in state.messages)
        if (m.ticket?.id == ticketId) m.copyWith(ticketHandled: handled) else m,
    ]);
  }
}

final mvAssistantProvider = StateNotifierProvider.autoDispose
    .family<MvAssistantNotifier, MvAssistantState, String>(
        (ref, id) => MvAssistantNotifier(ref, id));
