import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/state.dart';
import '../../../core/ws_client.dart';
import '../mv_models.dart';
import '../mv_state.dart';
import '../widgets/mv_common.dart';
import '../widgets/mv_network_image.dart';
import '../widgets/mv_theme.dart';
import '../widgets/mv_video_player.dart';

/// 步③定妆：3 候选定妆照 →（选定后）定妆视频 → 13 帧格勾选（facegate 分
/// 排序 + 过门帧预选）→ 拍板固化 viewRefs（身份真源）。
/// 数据全部来自 GET /v1/mv/projects/:id 的 character（cast_images / cast_video /
/// frames=cast_video 完成后机检回传）；未回传时如实等待态、整体禁用 ——
/// 不做假庆祝、不伪造定妆结果。帧格排序克制：只标「更像你的角度」分档，
/// 不评美丑（§5.1③ 纪律）。
class StepLook extends ConsumerStatefulWidget {
  const StepLook({super.key, required this.workId});
  final String? workId;

  static const int kFrameCells = 13;

  @override
  ConsumerState<StepLook> createState() => _StepLookState();
}

class _StepLookState extends ConsumerState<StepLook> {
  int? _pickedCast; // 选中的定妆照候选（0..2）

  /// 没有点选时默认「真选」实测相似度最高的一张（无分数/全空则取第一张）。
  /// 目的不是替用户做主，而是让卡片高亮与 pickedUrl 同源：
  /// 绝不再出现"看着已选中、按钮却是灰的"这种界面骗人的状态（契约 v5.6.20 同源要求）。
  int _bestCandidateIndex(List<MvCastCandidate> cands, int n) {
    int best = 0;
    double bestScore = -1;
    for (int i = 0; i < n && i < cands.length; i++) {
      final s = cands[i].score;
      if (s != null && s > bestScore) {
        bestScore = s;
        best = i;
      }
    }
    return best;
  }
  Set<String>? _selectedFrames; // 勾选帧 url（首次以 pass 帧预选）
  String? _frameSignature; // 数据签名变化时重新预选，build 内无写副作用
  bool _busy = false;
  Timer? _poll;
  StreamSubscription<WsEvent>? _wsSub;
  String? _watchedProjectId;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _watchProject(ref.read(mvWizardProvider(widget.workId)).project?.id);
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    _wsSub?.cancel();
    super.dispose();
  }

  void _watchProject(String? projectId) {
    if (_watchedProjectId == projectId) return;
    _poll?.cancel();
    _wsSub?.cancel();
    _watchedProjectId = projectId;
    if (projectId == null) return;
    _poll = Timer.periodic(
      const Duration(seconds: 3),
      (_) {
        if (!mounted) return;
        ref
            .read(mvProjectDetailProvider(projectId).notifier)
            .refresh(quiet: true);
        // 后台任务态也要跟着刷：否则任务失败后本帧永远停留在「已提交，等待出图」
        ref.read(mvWizardProvider(widget.workId).notifier).syncJobs();
      },
    );
    _wsSub = ref
        .read(wsClientProvider)
        .events
        .where((e) => e is MvProgressEvent && e.projectId == projectId)
        .listen((_) {
      if (!mounted) return;
      ref
          .read(mvProjectDetailProvider(projectId).notifier)
          .refresh(quiet: true);
    });
  }

  @override
  Widget build(BuildContext context) {
    final wizard = ref.watch(mvWizardProvider(widget.workId));
    ref.listen(mvWizardProvider(widget.workId), (_, next) {
      _watchProject(next.project?.id);
    });
    final n = ref.read(mvWizardProvider(widget.workId).notifier);
    final project = wizard.project;
    if (project == null) {
      return Center(
          child:
              Text('请先在步②确认主演', style: TextStyle(color: context.mvTextMuted)));
    }
    final detailState = ref.watch(mvProjectDetailProvider(project.id));
    final detail = detailState.detail;
    final character = (detail?.characters.isNotEmpty ?? false)
        ? detail!.characters.first
        : null;

    final castImages = <String>[
      ...?character?.castImages,
      // 兼容：老数据只回填单张 cast_image_url
      if ((character?.castImageUrl ?? '').isNotEmpty &&
          !(character?.castImages ?? const [])
              .contains(character!.castImageUrl))
        character.castImageUrl!,
    ];
    final cands = character?.castCandidates ?? const <MvCastCandidate>[];
    // 选中态必须"真"：优先用户点选 → 其次服务端已确认的那张 → 否则默认**真选**实测
    // 相似度最高的一张。旧写法在没有点选时把第 0 张画成已选中、pickedUrl 却仍为空，
    // 于是「用这张拍定妆视频」是灰的：界面显示"已选"而操作上没选，属于界面骗人。
    final String serverPick = (character?.castImageUrl ?? '').trim();
    final int? effectivePick = _pickedCast != null && _pickedCast! < castImages.length
        ? _pickedCast
        : (castImages.isEmpty
            ? null
            : (serverPick.isNotEmpty && castImages.contains(serverPick))
                ? castImages.indexOf(serverPick)
                : _bestCandidateIndex(cands, castImages.length));
    final pickedUrl = effectivePick == null || effectivePick >= castImages.length
        ? ''
        : castImages[effectivePick];
    // 身份门控的真相（呈现见下方 gateWarning，契约 v5.6.16）
    final gateRan = character?.castGateRan;
    final bestScore = character?.castBestScore;
    final castVideo = character?.castVideoUrl ?? '';
    // 帧格：机检回传帧按分排序（高分在前），上限 13 格；pass 帧默认勾选
    final frames = [...?character?.frames]
      ..sort((a, b) => (b.score ?? -1).compareTo(a.score ?? -1));
    final shownFrames = frames.take(StepLook.kFrameCells).toList();
    final frameReady = shownFrames.isNotEmpty;
    final signature = [
      character?.id ?? '',
      pickedUrl,
      castVideo,
      for (final f in shownFrames) '${f.url}:${f.pass}:${f.score}',
    ].join('|');
    final defaultSelected = <String>{
      for (final f in shownFrames)
        if (f.pass) f.url,
    };
    final selected = (_frameSignature == signature ? _selectedFrames : null)
            ?.where((u) => shownFrames.any((f) => f.url == u))
            .toSet() ??
        defaultSelected;
    final confirmed = character?.confirmed == true || wizard.lookConfirmed;
    final visibleError = mvUserVisibleText(detailState.error);
    // 门控没跑成时，这条横幅优先说这个（契约 v5.6.16）。过去 facegate 不可达只是执行侧
    // 一行日志 + 评分缺省，这里照样显示「定妆照已回传，点选一张」，让用户以为三张都是
    // 和主角脸对照过才发回来的 —— 把自己的失败藏进用户的损失里，正是这轮反复在猎的东西。
    // `gateRan == null`（老数据未标注）也不许读成"验过了"，同按未验呈现。
    final String? gateWarning = (castImages.isEmpty || confirmed)
        ? null
        : gateRan != true
            ? '身份门控没跑成（${character?.castGateReason ?? '未上报原因'}）：'
                '这 ${castImages.length} 张候选都没和主角脸对照过，挑之前请知悉。'
            : (bestScore != null && bestScore < kMvCastGateLine)
                ? '这 ${castImages.length} 张都没过身份门控：最像的一张相似度 ${(bestScore * 100).round()}%，'
                    '低于 ${(kMvCastGateLine * 100).round()}% 通过线。可以硬挑，但我们没验到像。'
                : null;
    // 真人通道的三张候选其实是**用户自己那张照片**的三档轻度处理 —— 这台引擎保不住脸（实测
    // h3-image-cast/edit 的身份余弦只有 -0.00~0.24 / 0.05~0.11，同人为 0.94 作标尺），所以执行侧
    // 不再让它造脸。不写清楚就等于让用户以为引擎给他出了三张定妆照（契约 v5.6.20）。
    final bool allPhoto = cands.isNotEmpty && cands.every((c) => c.isPhotoMaster);
    final String? photoNote = (castImages.isEmpty || confirmed || !allPhoto)
        ? null
        : '这三张的底是你的原片，引擎没有重画你的脸；三档处理力度 '
            '${cands.map((c) => c.denoise == null ? '?' : '${(c.denoise! * 100).round()}%').join(' / ')}'
            '${cands.any((c) => c.score != null) ? '，实测相似度 ${cands.map((c) => c.score == null ? '未验' : '${(c.score! * 100).round()}%').join(' / ')}' : ''}'
            '。处理越轻越像你，越重越容易走样。';
    final lookMessage = visibleError.trim().isNotEmpty
        ? visibleError
        : (gateWarning ??
            photoNote ??
            (confirmed
                ? '定妆已拍板固化，身份参考以服务端回执为准。'
                : frameReady
                    ? '定妆视频与角度帧已就绪，勾选后拍板固化。'
                    : castVideo.isNotEmpty
                        ? '定妆视频已回传，角度帧机检结果生成中。'
                        : castImages.isNotEmpty
                            ? '定妆照已回传，点选一张后拍摄定妆视频。'
                            : wizard.castJobFailed
                                    ? '定妆照生成失败：${wizard.castJobError ?? '引擎未回报原因'}。可点下方「重拍定妆照」。'
                                    : wizard.videoJobFailed
                                        ? '定妆视频生成失败：${wizard.videoJobError ?? '引擎未回报原因'}。可点下方「重拍定妆视频」。'
                                        : wizard.jobNote ??
                                '定妆照任务已提交，等待剧组出图（约 15 秒/张 ×3）。'));
    final lookBusy = detailState.error == null &&
        !confirmed &&
        !wizard.castJobFailed &&
        !wizard.videoJobFailed &&
        (castImages.isEmpty || (castVideo.isNotEmpty && !frameReady));

    return MvLeaveGuard(
      busy: _busy,
      message: '定妆视频或角度帧拍板仍在提交中。离开不会取消后台任务，'
          '但可能看不到本次回执。确定离开吗？',
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
        children: [
          // 诚实横幅
          _WaitBanner(text: lookMessage, busy: lookBusy),
          SizedBox(height: 12),
          const _Label('定妆照候选 · 3 张（点选一张做主演定妆）'),
          SizedBox(height: 8),
          Row(
            children: [
              for (var i = 0; i < 3; i++) ...[
                if (i > 0) SizedBox(width: 8),
                Expanded(
                  child: _CandidateTile(
                    index: i,
                    url: i < castImages.length ? castImages[i] : null,
                    score: i < cands.length ? cands[i].score : null,
                    denoise: i < cands.length ? cands[i].denoise : null,
                    selected: castImages.isNotEmpty &&
                        effectivePick != null &&
                        effectivePick < castImages.length &&
                        i == effectivePick,
                    onTap: castImages.isEmpty || confirmed
                        ? null
                        : () => setState(() {
                              _pickedCast = i;
                              _selectedFrames = null; // 换定妆照后帧格重新预选
                              _frameSignature = null;
                            }),
                    onPreview: i < castImages.length
                        ? () => showMvImagePreview(context,
                            url: castImages[i], title: '定妆照候选 ${i + 1}')
                        : null,
                  ),
                ),
              ],
            ],
          ),
          SizedBox(height: 8),
          // 拍定妆视频（cast_video：约 5 秒多角度转头，~5 分钟）
          if (!confirmed && (castVideo.isEmpty || pickedUrl.isNotEmpty))
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: (_busy || pickedUrl.isEmpty || castVideo.isNotEmpty)
                    ? null
                    : () async {
                        setState(() => _busy = true);
                        try {
                          final err = await n.dispatchCastVideo(pickedUrl);
                          if (!mounted) return;
                          if (!context.mounted) return;
                          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                              content: Text(err ?? '定妆视频任务已提交，约需 5 分钟')));
                          ref
                              .read(
                                  mvProjectDetailProvider(project.id).notifier)
                              .refresh(quiet: true);
                        } finally {
                          if (mounted) setState(() => _busy = false);
                        }
                      },
                icon: _busy
                    ? SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : Icon(Icons.videocam, size: 16),
                label: Text(castVideo.isEmpty ? '用这张拍定妆视频' : '重新拍定妆视频',
                    style: TextStyle(fontSize: 12.5)),
              ),
            ),
          // 失败必须给出路：任务到 failed/canceled 终态时显出重拍入口（不是"再等等"）。
          // 成功态也必须给得出路（V50，真机抓到）：三张脸出来了却不满意，屏幕上却一个
          // 重拍按钮都没有，用户只能干看着。服务端早就支持重派（POST …/jobs 实测 202 且
          // idempotent:false、正常扣费），App 侧 retryCastImage 也只挡两种情形，缺的从来
          // 只是这个入口。两条红线保留：任务在飞不许再给（白烧引擎与 ⚡）、拍板固化后不许
          // 再给（改了脸，已确认的角色就和首帧对不上了）。
          if (!confirmed &&
              (wizard.castJobFailed ||
                  wizard.videoJobFailed ||
                  (cands.isNotEmpty && !wizard.castJobInFlight)))
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: _busy
                    ? null
                    : () async {
                        setState(() => _busy = true);
                        try {
                          // 视频没失败过就不要去重拍视频：cast 失败与成功态都是重拍定妆照。
                          final againCast = !wizard.videoJobFailed;
                          final err = againCast
                              ? await n.retryCastImage()
                              : await n.retryCastVideo(pickedUrl);
                          if (!mounted) return;
                          if (!context.mounted) return;
                          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                              content: Text(err ??
                                  (againCast
                                      ? '定妆照已重新发起'
                                      : '定妆视频已重新发起'))));
                          ref
                              .read(
                                  mvProjectDetailProvider(project.id).notifier)
                              .refresh(quiet: true);
                        } finally {
                          if (mounted) setState(() => _busy = false);
                        }
                      },
                icon: _busy
                    ? SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : Icon(Icons.refresh_rounded, size: 16),
                label: Text(
                    wizard.castJobFailed
                        ? '重拍定妆照'
                        : (wizard.videoJobFailed
                            ? '重拍定妆视频'
                            : '再拍一组定妆照'),
                    style: TextStyle(fontSize: 12.5)),
              ),
            ),
          SizedBox(height: 12),
          // 没出片时不许顶着「约 5 秒」的标题摆一张人像 —— 封面是首帧，不是成片（契约 v5.6.20）
          _Label(castVideo.isEmpty
              ? '定妆视频（未拍 · 下方是你选中的首帧）'
              : '定妆视频（多角度转头 · 约 5 秒）'),
          SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(14),
            child: Stack(
              children: [
                MvVideoPlayer(
                  url: castVideo.isEmpty ? null : castVideo,
                  coverUrl: pickedUrl.isEmpty ? null : pickedUrl,
                  aspectRatio: 9 / 16,
                  placeholderHint: '定妆视频待执行器出片后显示',
                ),
                if (castVideo.isEmpty)
                  Positioned(
                    left: 10,
                    top: 10,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.62),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        child: Text('未拍',
                            style: TextStyle(
                                color: Colors.white,
                                fontSize: 11,
                                fontWeight: FontWeight.w600)),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          SizedBox(height: 16),
          const _Label('满意角度帧格 · 13 帧（勾选后拍板固化）'),
          SizedBox(height: 4),
          Text(
              frameReady
                  ? '高分帧在前，过门帧已默认勾选；只按「更像你」排序，不评美丑。'
                  : '定妆视频产出后，逐帧评分自动填入帧格（机检回传，未回传前如实禁用）。',
              style: TextStyle(fontSize: 11, color: context.mvTextMuted)),
          SizedBox(height: 8),
          _FrameGrid(
            frames: shownFrames,
            enabled: frameReady && !confirmed,
            selected: selected,
            onToggle: (url) => setState(() {
              if (_frameSignature != signature) {
                _selectedFrames = {...selected};
                _frameSignature = signature;
              }
              if (selected.contains(url)) {
                _selectedFrames!.remove(url);
              } else {
                _selectedFrames!.add(url);
              }
            }),
          ),
          SizedBox(height: 14),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              // 拍板权在人：仅当候选 + 帧格勾选就绪才亮按钮
              onPressed: (frameReady &&
                      selected.isNotEmpty &&
                      !confirmed &&
                      !_busy)
                  ? () async {
                      setState(() => _busy = true);
                      try {
                        final sel = <Map<String, dynamic>>[
                          for (final f in shownFrames)
                            if (selected.contains(f.url))
                              {
                                'url': f.url,
                                if (f.score != null) 'score': f.score,
                                'sel': true
                              },
                        ];
                        final ok = await n.confirmCastFrames(
                            castImageUrl: pickedUrl, frameSel: sel);
                        if (!mounted) return;
                        if (!context.mounted) return;
                        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                            content: Text(ok
                                ? '已拍板固化 ${sel.length} 个角度帧，去下一步'
                                : '拍板未生效（帧数据或定妆照未就绪），稍后再试')));
                        if (ok) {
                          ref
                              .read(
                                  mvProjectDetailProvider(project.id).notifier)
                              .refresh(quiet: true);
                        }
                      } finally {
                        if (mounted) setState(() => _busy = false);
                      }
                    }
                  : null,
              icon: confirmed
                  ? Icon(Icons.verified_outlined, size: 18)
                  : Icon(Icons.lock_outline, size: 18),
              label: Text(confirmed
                  ? '已拍板固化（${selected.isEmpty ? '帧已固化' : '${selected.length} 帧'}）'
                  : frameReady
                      ? '拍板固化选定的角度'
                      : '拍板固化（待帧格就绪）'),
            ),
          ),
          SizedBox(height: 8),
          Text(
            '诚实提示：后台定妆链路未回传前，本页保持等待态；不会伪造定妆结果。',
            style: TextStyle(fontSize: 11, color: context.mvTextMuted),
          ),
        ],
      ),
    );
  }
}

class _Label extends StatelessWidget {
  const _Label(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(text,
        style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w700,
            color: context.mvTextSecondary));
  }
}

class _WaitBanner extends StatelessWidget {
  const _WaitBanner({required this.text, required this.busy});
  final String text;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final color = busy ? context.mvWarning : context.mvSuccess;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: color.withValues(alpha: .07),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: .3)),
      ),
      child: Row(
        children: [
          if (busy)
            SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(
                    strokeWidth: 2, color: context.mvWarning))
          else
            Icon(Icons.check_circle_outline, size: 16, color: color),
          SizedBox(width: 10),
          Expanded(
              child: Text(mvHuman(text),
                  style: TextStyle(fontSize: 12, color: color, height: 1.4))),
        ],
      ),
    );
  }
}

/// 单个候选位：有 url 渲染图（可点选），否则等待占位
/// 定妆候选的身份相似度通过线（SP-MV-3 量化口径，与判词 V14-① 的 `≥0.6` 同源）。
/// 改这里必须同时改 `test/acceptance/v14_mv_instrumental.test.js` 的过门线 —— 否则界面说
/// "过门"而判词说"没过"，两边各说各话，等于没有这条线。
const double kMvCastGateLine = 0.6;

/// 候选格子上的相似度角标：过线绿、未过线黄、**没打分写「未验」**（灰）。
class _ScoreBadge extends StatelessWidget {
  const _ScoreBadge({this.score});
  final double? score;

  @override
  Widget build(BuildContext context) {
    final s = score;
    final passed = s != null && s >= kMvCastGateLine;
    final color = s == null
        ? context.mvTextMuted
        : (passed ? context.mvSuccess : context.mvWarning);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: .55),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        s == null ? '未验' : '${(s * 100).round()}',
        style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700, color: color),
      ),
    );
  }
}

class _DenoiseBadge extends StatelessWidget {
  const _DenoiseBadge({required this.denoise});
  final double denoise;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: .55),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        '处理${(denoise * 100).round()}%',
        style: TextStyle(
            fontSize: 9, fontWeight: FontWeight.w700, color: context.mvTextMuted),
      ),
    );
  }
}

class _CandidateTile extends StatelessWidget {
  const _CandidateTile(
      {required this.index,
      required this.url,
      required this.selected,
      this.score,
      this.denoise,
      this.onTap,
      this.onPreview});
  final int index;
  final String? url;
  final bool selected;

  /// facegate 与主角脸对照出的相似度（0~1）；null = 本轮没打分（未验脸）
  final double? score;

  /// 真人通道：这张候选相对**用户原片**的处理力度（img2img denoise）。
  /// 不露出来，用户会以为三张都是引擎画的定妆照 —— 而它们其实是自己那张照片。
  final double? denoise;
  final VoidCallback? onTap;
  final VoidCallback? onPreview;

  @override
  Widget build(BuildContext context) {
    final has = (url ?? '').isNotEmpty;
    return Semantics(
      button: true,
      selected: selected,
      label: '定妆照候选 ${index + 1}'
      '${score == null ? '，未验脸' : '，相似度 ${(score! * 100).round()}%'}'
      '${denoise == null ? '' : '，对原片处理力度 ${(denoise! * 100).round()}%'}'
      '${selected ? '，已选中' : ''}',
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: AspectRatio(
          aspectRatio: 2 / 3,
          child: Container(
            decoration: BoxDecoration(
              color: context.mvSurfaceRaised.withValues(alpha: .04),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                  color: selected
                      ? Theme.of(context).colorScheme.primary
                      : context.mvBorder,
                  width: selected ? 2 : 1),
            ),
            clipBehavior: Clip.antiAlias,
            child: Stack(
              fit: StackFit.expand,
              children: [
                has
                    ? MvNetworkImage(
                        url: url!,
                        cacheWidth: 260,
                        semanticLabel: '定妆照候选 ${index + 1}')
                    : _waiting(context, first: index == 0 && !has),
                if (has)
                  Positioned(
                    left: 4,
                    top: 4,
                    // 相似度角标：让用户挑「最像主角的那张」而不是凭眼缘猜。
                    // 没打分必须明写「未验」——留白会被读成 0 分或被无视，那还是藏信息。
                    child: _ScoreBadge(score: score),
                  ),
                if (has && denoise != null)
                  Positioned(
                    left: 4,
                    bottom: 4,
                    // 真人通道的候选是**用户原片**的轻度处理版，处理力度必须写在图上：
                    // 越大越不像原片（实测 denoise .1→相似度 0.80、.2→0.66、.35→0.48）。
                    child: _DenoiseBadge(denoise: denoise!),
                  ),
                if (selected)
                  Positioned(
                    top: 4,
                    right: 4,
                    child: Icon(Icons.check_circle_rounded,
                        size: 16, color: context.mvSuccess),
                  ),
                if (has && onPreview != null)
                  Positioned(
                    right: 3,
                    bottom: 3,
                    child: MvZoomButton(onPressed: onPreview!),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _waiting(BuildContext context, {required bool first}) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (first)
            SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2))
          else
            Icon(Icons.portrait_outlined, size: 18, color: context.mvTextMuted),
          SizedBox(height: 6),
          Text(first ? '生成中' : '待生成',
              style: TextStyle(fontSize: 10, color: context.mvTextMuted)),
        ],
      ),
    );
  }
}

/// 13 帧格：机检帧就绪后可勾选（过门帧默认选中）；未就绪整体禁用
class _FrameGrid extends StatelessWidget {
  const _FrameGrid({
    required this.frames,
    required this.enabled,
    required this.selected,
    required this.onToggle,
  });
  final List<MvFrame> frames;
  final bool enabled;
  final Set<String> selected;
  final ValueChanged<String> onToggle;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, constraints) => GridView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: mvFrameColumns(constraints.maxWidth),
            childAspectRatio: 0.68,
            crossAxisSpacing: 8,
            mainAxisSpacing: 8,
          ),
          itemCount: StepLook.kFrameCells,
          itemBuilder: (ctx, i) {
            if (i >= frames.length) {
              return ExcludeSemantics(
                child: Opacity(
                  opacity: 0.45,
                  child: Container(
                    decoration: BoxDecoration(
                      color: context.mvSurfaceRaised.withValues(alpha: 0.04),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: context.mvBorder),
                    ),
                    child: Center(
                      child: Text('${i + 1}',
                          style: TextStyle(
                              fontSize: 11, color: context.mvTextMuted)),
                    ),
                  ),
                ),
              );
            }
            final f = frames[i];
            final sel = selected.contains(f.url);
            return Semantics(
              button: true,
              selected: sel,
              enabled: enabled,
              label: '第 ${i + 1} 个角度帧${sel ? '，已勾选' : ''}',
              hint: enabled ? '点击勾选，放大按钮查看大图' : '帧格已固化',
              child: Opacity(
                opacity: enabled ? 1 : 0.45,
                child: GestureDetector(
                  onTap: enabled ? () => onToggle(f.url) : null,
                  child: Container(
                    decoration: BoxDecoration(
                      color: context.mvSurfaceRaised.withValues(alpha: 0.04),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                          color:
                              sel ? context.mvColors.primary : context.mvBorder,
                          width: sel ? 2 : 1),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        MvNetworkImage(
                            url: f.url,
                            cacheWidth: 180,
                            semanticLabel: '第 ${i + 1} 个角度帧'),
                        Positioned(
                          left: 0,
                          right: 0,
                          bottom: 0,
                          child: Container(
                            color:
                                context.mvColors.scrim.withValues(alpha: 0.62),
                            padding: const EdgeInsets.symmetric(
                                horizontal: 4, vertical: 1),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Text('${i + 1}',
                                    style: TextStyle(
                                        fontSize: 8.5,
                                        color: context.mvOnScrim)),
                                if (f.score != null)
                                  Text(f.score!.toStringAsFixed(2),
                                      style: TextStyle(
                                          fontSize: 8.5,
                                          color: context.mvOnScrim)),
                              ],
                            ),
                          ),
                        ),
                        if (sel)
                          Positioned(
                              top: 2,
                              left: 2,
                              child: Icon(Icons.check_circle,
                                  size: 12, color: context.mvSuccess)),
                        Positioned(
                          top: 1,
                          right: 1,
                          child: MvZoomButton(
                            label: '放大第 ${i + 1} 帧',
                            onPressed: () => showMvImagePreview(context,
                                url: f.url, title: '角度帧 ${i + 1}'),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      );
}
