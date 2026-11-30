#!/usr/bin/env bash
# 智能体线验证包：唯一构建入口（2026-11-30）
#
# 为什么要有这个脚本（老板原话「小米13 上怎么有一堆 musicbox，搞不清楚哪个是哪个，别搞那么乱好不好」）：
# 这条线过去每验一轮就换一个新包名后缀（.ag5→.ag7→.ag8）来避免覆盖别人的构建，
# 防住了「偷别人构建」，代价是桌面上六颗长得一样的图标 —— 区分手段（包名）恰好是不可读的那个。
# 拍板的规矩：**一条线一个包名、永久固定，版本靠屏幕上看得见，不靠包名**
# （契约正文见 CONTRACTS.md「智能体线验证包：一条线一个包名」）。
# 于是本脚本做三件事：① 后缀缺省 .agent 且**不再递增**；② 让构建身份进 versionName（gradle 侧自动）；
# ③ 装之前把「产物是不是刚编出来的、包名对不对」硬校验一遍 —— 2026-11-30 真出过事故：
#    gradle 构建失败后 build/ 里躺着 11-30 00:49 的陈旧 apk（.ag9 / versionName 0.1.0），
#    差一点被当成本轮产物装上小米13。僵尸产物比构建失败更危险，因为它看起来像成功。
#
# 用法：
#   bash scripts/agent_build.sh [额外的 flutter build 参数…]
#   MB_BASE_URL=http://100.81.83.59:7900 bash scripts/agent_build.sh
#   MB_APP_ID_SUFFIX=.mi13 bash scripts/agent_build.sh      # 例外：需要跟别人的包并排时才显式给
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$ROOT/src/app"
FLUTTER="${FLUTTER:-$HOME/flutter/bin/flutter}"
APK="$APP_DIR/build/app/outputs/flutter-apk/app-debug.apk"

# 一条线一个包名：缺省 .agent（用 ${VAR-default} 而不是 ${VAR:-default} ——
# 显式给空串是"我就是要正式包名"的有意的例外，不该被静悄悄改回 .agent）。
SUFFIX="${MB_APP_ID_SUFFIX-.agent}"
export MB_APP_ID_SUFFIX="$SUFFIX"
EXPECTED_PACKAGE="com.musicbox.musicbox${SUFFIX}"

if [ ! -x "$FLUTTER" ]; then
  echo "✗ 找不到 flutter（$FLUTTER）。给 FLUTTER=/path/to/flutter 再跑。" >&2
  exit 2
fi

# ── 清僵尸：先记下旧产物的 sha256/mtime，构建后必须与它不同，否则一律判"没编出来" ──
OLD_SHA=""
OLD_MTIME=""
case "$APK" in
  "$APP_DIR"/build/app/outputs/flutter-apk/app-debug.apk) ;;  # 路径自检：只删自己那一颗
  *) echo "✗ 产物路径不对劲，拒绝动手：$APK" >&2; exit 2 ;;
esac
if [ -f "$APK" ]; then
  OLD_SHA="$(sha256sum "$APK" | awk '{print $1}')"
  OLD_MTIME="$(stat -c %Y "$APK" 2>/dev/null || echo 0)"
  echo "· 存在旧产物 sha256=${OLD_SHA:0:12}… mtime=$(date -d "@$OLD_MTIME" '+%F %T')，先移开防冒充"
  rm -f "$APK"
fi

BUILD_START="$(date +%s)"
echo "· 构建：MB_APP_ID_SUFFIX=$SUFFIX → $EXPECTED_PACKAGE"
[ -n "${MB_BASE_URL:-}" ] && set -- --dart-define=MUSICBOX_BASE_URL="$MB_BASE_URL" "$@"
( cd "$APP_DIR" && "$FLUTTER" build apk --debug "$@" )

# ── 硬校验（三条都过才算有一颗可装的包）──
[ -f "$APK" ] || { echo "✗ 构建没有产出 APK（$APK）—— 别装任何'看起来是产物'的旧包" >&2; exit 1; }
NEW_MTIME="$(stat -c %Y "$APK" 2>/dev/null || echo 0)"
[ "$NEW_MTIME" -ge "$BUILD_START" ] || { echo "✗ 产物 mtime($(date -d "@$NEW_MTIME" '+%F %T')) 早于本次构建开始，是陈旧包" >&2; exit 1; }
NEW_SHA="$(sha256sum "$APK" | awk '{print $1}')"
if [ -n "$OLD_SHA" ] && [ "$NEW_SHA" = "$OLD_SHA" ]; then
  echo "✗ 产物与被移开的旧包 sha256 完全相同（$NEW_SHA）—— 构建其实没重新出包，别装" >&2
  exit 1
fi

MANIFEST_CHECK() {  # 包名与 versionName 从 AndroidManifest 里取，不信构建日志
  local aapt=""
  for c in aapt aapt2 "${ANDROID_HOME:-$HOME/Android/Sdk}/build-tools/aapt"; do
    if command -v "$c" >/dev/null 2>&1; then aapt="$c"; break; fi
  done
  if [ -n "$aapt" ]; then
    "$aapt" dump badging "$APK" 2>/dev/null | grep -E "^package:|versionName=" | head -2
  else
    # 没装 aapt 时的退路：二进制清单里的字符串（设备侧取证用的同一招）
    unzip -p "$APK" AndroidManifest.xml 2>/dev/null | strings -el | grep -i musicbox | head -3
  fi
}
echo "· 清单实况："
MANIFEST_CHECK || true

ACTUAL_PACKAGE="$( { aapt dump badging "$APK" 2>/dev/null || true; } | sed -n "s/.*package: name='\([^']*\)'.*/\1/p" | head -1)"
if [ -n "$ACTUAL_PACKAGE" ] && [ "$ACTUAL_PACKAGE" != "$EXPECTED_PACKAGE" ]; then
  echo "✗ 包名不符：清单里是 $ACTUAL_PACKAGE，期望 $EXPECTED_PACKAGE —— 不许装" >&2
  exit 1
fi

echo "✓ 可装：$APK"
echo "  sha256 $NEW_SHA"
echo "  package $EXPECTED_PACKAGE"
echo "  装：adb -s <目标> install -r '$APK'   （同包名同签名 → -r 覆盖，数据不动）"
echo "  屏幕对账：「我的」页最底部那行应显示 <git短哈希>-<yyyyMMddHHmm> $EXPECTED_PACKAGE，长按可复制"
