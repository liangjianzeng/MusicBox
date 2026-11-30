import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// 构建身份（2026-11-30，老板原话「小米13 上怎么有一堆 musicbox，搞不清楚哪个是哪个，别搞那么乱好不好」）。
///
/// 事故根子在这条线自己：每验一轮换一个新包名后缀（`.ag5→.ag7→.ag8`）来避免覆盖别人的构建，
/// 防住了「偷别人构建」，却造出六颗长得一模一样的图标 —— 包名成了唯一的区分手段，而它在桌面上不可读。
/// 老板拍板的规矩：**一条线一个包名、永久固定，版本靠屏幕上看得见，不靠包名**
/// （见 CONTRACTS.md「智能体线验证包：一条线一个包名」）。
///
/// 所以这里只负责把「这台跑的是哪个构建」显示出来并让人一键取证：
/// `versionName` 由 [android/app/build.gradle] 在 debug 构建时写成 `<git 短哈希>-<yyyyMMddHHmm>`，
/// 本文件在**运行期**向 `PackageManager` 取安装清单里的真值 —— 刻意不在 Dart 里写死字符串：
/// 写死的假数跟 `aapt dump badging` 对不上，那正是这次要根治的「看着像、其实不知道是哪个」。
const MethodChannel kBuildInfoChannel = MethodChannel('musicbox/build_info');

/// 一次安装的构建身份。取不到时不抛异常，一律退成 `unknown-*`（判词要求：不许崩）。
@immutable
class BuildIdentity {
  const BuildIdentity({
    required this.versionName,
    required this.packageName,
    this.versionCode,
  });

  static const String unknownVersion = 'unknown-unknown';
  static const String unknownPackage = 'unknown';
  static const BuildIdentity unknown = BuildIdentity(
    versionName: unknownVersion,
    packageName: unknownPackage,
  );

  /// 安装清单里的 versionName，形如 `a1b2c3d-202611301115`；拿不到 git 时是 `unknown-<时间戳>`。
  final String versionName;

  /// 安装清单里的包名，形如 `com.musicbox.musicbox.agent`。
  final String packageName;
  final int? versionCode;

  static final RegExp _gitStamp = RegExp(r'^[0-9a-fA-F]{7,40}-\d{12}$');

  /// 屏幕上看到的那串，**与长按复制进剪贴板的内容一字不差**：
  /// `versionName` + 单个 ASCII 空格 + 包名（取证时按空格 split，token1 对 badging、token2 对包名）。
  String get label => '$versionName $packageName';

  /// 是否拿到了 git 短哈希（`unknown-…` 时 false，只影响样式，不影响显示）。
  bool get hasGitIdentity => _gitStamp.hasMatch(versionName);

  /// 取不到 git（但仍拿到时间戳）也归到这里：显示照旧，不崩、不空屏。
  bool get isUnknownVersion => !hasGitIdentity;

  factory BuildIdentity.fromMap(Map<Object?, Object?>? map) {
    if (map == null) return unknown;
    final v = '${map['versionName'] ?? ''}'.trim();
    final p = '${map['packageName'] ?? ''}'.trim();
    final raw = map['versionCode'];
    return BuildIdentity(
      versionName: v.isEmpty ? unknownVersion : v,
      packageName: p.isEmpty ? unknownPackage : p,
      versionCode: raw is int ? raw : int.tryParse('$raw'),
    );
  }

  @override
  String toString() => 'BuildIdentity($label)';
}

/// 读构建身份。**任何**取不到的路径（通道没实现、平台没原生、返回 null、抛异常）
/// 都退到编译期 `--dart-define` 兜底，再退到 `unknown-*`，绝不向上抛。
Future<BuildIdentity> readBuildIdentity({MethodChannel? channel}) async {
  try {
    final res = await (channel ?? kBuildInfoChannel).invokeMethod<Object?>('get');
    if (res is Map) {
      return BuildIdentity.fromMap(res.cast<Object?, Object?>());
    }
  } catch (_) {
    // 真机缺原生实现 / 单测里没挂 mock / iOS 未落地：统统静默退回，页面不许因此崩。
  }
  const defineVersion = String.fromEnvironment('MB_BUILD_ID', defaultValue: '');
  const definePackage = String.fromEnvironment('MB_APP_ID', defaultValue: '');
  if (defineVersion.isNotEmpty || definePackage.isNotEmpty) {
    return BuildIdentity(
      versionName: defineVersion.isEmpty ? BuildIdentity.unknownVersion : defineVersion,
      packageName: definePackage.isEmpty ? BuildIdentity.unknownPackage : definePackage,
    );
  }
  return BuildIdentity.unknown;
}

/// 「我的」页最底部那一行：构建号 + 包名，**长按复制**。
///
/// 刻意用 `onLongPress` 而不是 `onTap`：这一格不需要跳转，短按留给滚动不误触；
/// 与它上面的「服务器地址」等 ListTile 不同，它不导航、不改状态，纯只读取证。
class BuildNumberTile extends StatefulWidget {
  const BuildNumberTile({super.key, this.channel});

  /// 测试注入用；真机走默认通道。
  final MethodChannel? channel;

  static const Key labelKey = Key('me-build-number-label');

  @override
  State<BuildNumberTile> createState() => _BuildNumberTileState();
}

class _BuildNumberTileState extends State<BuildNumberTile> {
  BuildIdentity _identity = BuildIdentity.unknown;

  @override
  void initState() {
    super.initState();
    // 先按 unknown 渲染：构建号取不到时页面也必须回答「我不知道」，而不是留白让人以为没装。
    readBuildIdentity(channel: widget.channel).then((id) {
      if (mounted) setState(() => _identity = id);
    });
  }

  Future<void> _copyToClipboard() async {
    final text = _identity.label;
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    // maybeOf：没有 Scaffold 祖先（弹层/单测）时不崩，只是少一条提示。
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text('已复制构建号 $text'), duration: const Duration(seconds: 2)),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListTile(
      dense: true,
      visualDensity: const VisualDensity(vertical: -2),
      contentPadding: const EdgeInsets.symmetric(horizontal: 4),
      leading: const Icon(Icons.tag_outlined, size: 16),
      title: const Text('构建号',
          style: TextStyle(fontSize: 11, color: Colors.white38)),
      subtitle: Text(
        _identity.label,
        key: BuildNumberTile.labelKey,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 11,
          fontFamily: 'monospace',
          color: _identity.isUnknownVersion ? Colors.white30 : Colors.white54,
        ),
      ),
      onLongPress: _copyToClipboard,
    );
  }
}
