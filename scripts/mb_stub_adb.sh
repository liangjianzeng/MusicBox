#!/usr/bin/env bash
# ================================================================================
# mb_stub_adb.sh —— **假 adb**：给"装包入口"自己当被测设备用（scripts/verify_build_entry.mjs 用它）
#
# 为什么要它：装包这条路（`--install`）坏了的时候，flutter test 全绿、Dart 一行没错 —— 坏的是脚本。
# 要证明"给了 --install 真的会装"、"adb 回 Success 但设备侧没变必须判红"，只能把入口跑一遍；
# 跑在真机上就是拿验收机当测试台（老板的原话：K90 是人工验收机，不是你的玩具）。所以造一台假的：
# 入口照原样跑，adb 这一层由本脚本顶掉，**一个字节都不往真机写**。
#
# 用法（只由 MB_ADB 指过来，别手点）：
#   MB_ADB=/path/to/mb_stub_adb.sh MB_DEVICE_TAG=stubgate bash scripts/agent_build.sh --verify --install STUB-…
# 行为由这几个环境变量控制：
#   STUB_LOG     调用记录（每行一条 `adb …`；机检靠它断言"真调了 install"）
#   STUB_STATE   设备侧状态文件（VN=/VC=/LUT= 三行；install 成功后翻成本轮那颗）
#   STUB_VN/STUB_VC/STUB_LUT  install 之后设备侧应当显示的身份/号/lastUpdateTime
#   STUB_APK     pull 时拷回本地的真 apk（让"pm path→pull→sha256/cmp 逐字相等"那件能真过）
#   STUB_STALE=1 install 后**故意不变**（模拟"PackageManager 把 -r 跳过了却照样回 Success"）
#   STUB_PKG     包名（默认 com.musicbox.musicbox.agent）
#   —— 以下三个管"装包前只读探测"（2026-12-02，判连通必须站在设备上打）——
#   STUB_PREFS     非空 = 设备内「服务器设置」存过这个基址；空 = 没存过（入口该回退打包默认）
#   STUB_PROBE     ok(默认)=设备侧 200 ｜ fail=Connection refused + http_code=000 ｜ 404=根路径没路由
#   STUB_NOTOOLS=1 设备上既没 curl 也没 nc ⇒ 探测**未做**（判据不许把"没测"当"通"，也不许本机 curl 顶格）
# 纪律：本脚本不碰任何真设备、不碰网络、不删文件；它写的只有 $STUB_LOG / $STUB_STATE 两个由调用方指定的文件。
# ================================================================================
set -uo pipefail
: "${STUB_LOG:?需要 STUB_LOG}"; : "${STUB_STATE:?需要 STUB_STATE}"
: "${STUB_VN:=0000000·agent}"; : "${STUB_VC:=1}"; : "${STUB_LUT:=2026-11-01 00:00:00}"
: "${STUB_PKG:=com.musicbox.musicbox.agent}"

printf 'adb %s\n' "$*" >> "$STUB_LOG"
[ "${1:-}" = "-s" ] && shift 2
sub="${1:-}"; shift || true
rest="$*"
get() { sed -n "s/^$1=//p" "$STUB_STATE" | head -1; }

case "$sub" in
  get-state) echo "device"; exit 0 ;;
  install)
    printf 'Success\n'
    # adb 回 Success **不等于**装上了 —— STUB_STALE=1 就是演这个形状：回 Success 但状态纹丝不动
    if [ "${STUB_STALE:-0}" != "1" ]; then
      printf 'VN=%s\nVC=%s\nLUT=%s\n' "$STUB_VN" "$STUB_VC" "$STUB_LUT" > "$STUB_STATE"
    fi
    exit 0 ;;
  pull)
    cp "${STUB_APK:-/dev/null}" "${2:-/dev/null}" 2>/dev/null || true
    printf '1 file pulled, 0 skipped.\n'; exit 0 ;;
  shell)
    case "$rest" in
      *"am get-current-user"*)   echo "0" ;;
      *"dumpsys activity users"*) echo "  mCurrentUser=0" ;;
      # 装包前只读探测的三件套（2026-12-02）：读设备上存的基址 + 设备上有什么 http 工具 + 设备侧真打一次
      *"run-as "*shared_prefs*)
        # 设备内「服务器设置」存过基址才有这个 key；STUB_PREFS 空 = 没存过 ⇒ 入口该回退到打包默认
        [ -n "${STUB_PREFS:-}" ] && printf '<map><string name="flutter.cfg_base_url">%s</string></map>\n' "$STUB_PREFS"
        ;;
      *"command -v curl"*|*"command -v nc"*)
        [ "${STUB_NOTOOLS:-0}" = "1" ] || echo "/system/bin/curl"
        ;;
      *"curl -sS "*)
        # STUB_PROBE：ok=200（默认）｜fail=连不上（Connection refused + http_code=000）｜404=根路径没路由
        case "${STUB_PROBE:-ok}" in
          fail) printf 'curl: (7) Failed to connect to 100.81.83.59 port 7900 after 4 ms: Connection refused\nhttp_code=000 time=0.004909\n' ;;
          404)  printf 'http_code=404 time=0.082751\n' ;;
          *)    printf 'http_code=200 time=0.046424\n' ;;
        esac
        ;;
      *"mCurrentFocus"*)         printf '  mCurrentFocus=Window{stub u0 %s/%s.MainActivity}\n' "$STUB_PKG" "$STUB_PKG" ;;
      *"pm list packages"*)      printf 'package:%s\n' "$STUB_PKG" ;;
      *"pm path"*)               printf 'package:/data/app/~~stub/%s-stub==/base.apk\n' "$STUB_PKG" ;;
      *monkey*)                  echo "Events injected: 1" ;;
      *"dumpsys package"*)
        # 形状照抄 K40 实物（tmp/evidence/k40-*/dumpsys-peruser*.txt），含 Android 13+ 那个**光杆 User 0:** 诱饵块
        printf '  Package [%s] (stub):\n' "$STUB_PKG"
        printf '    codePath=/data/app/~~stub/%s-stub==\n' "$STUB_PKG"
        printf '    versionCode=%s minSdk=23 targetSdk=35\n' "$(get VC)"
        printf '    versionName=%s\n' "$(get VN)"
        printf '    lastUpdateTime=%s\n' "$(get LUT)"
        printf '    User 0: ceDataInode=74432 installed=true hidden=false suspended=false distractionFlags=0 stopped=false notLaunched=false enabled=0 instant=false virtual=false\n'
        printf '    signing Key Set:\n'
        printf '    User 0:\n'
        ;;
      *) echo "" ;;
    esac
    exit 0 ;;
  *) exit 0 ;;
esac
