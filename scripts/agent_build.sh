#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# 智能体线验证包：唯一构建入口（2026-11-30 立，同日两轮真事故后加固）
#
# 为什么要有这个脚本（老板原话「小米13 上怎么有一堆 musicbox，搞不清楚哪个是哪个，别搞那么乱好不好」）：
# 这条线过去每验一轮就换一个新包名后缀（.ag5→.ag7→.ag8）来避免覆盖别人的构建，
# 防住了「偷别人构建」，代价是桌面上六颗长得一样的图标 —— 区分手段（包名）恰好是不可读的那个。
# 拍板的规矩：**一条线一个包名、永久固定，版本靠屏幕上看得见，不靠包名**
# （契约正文见 CONTRACTS.md「智能体线验证包：一条线一个包名」）。
#
# ── 2026-11-30 下午两条真事故，本文件为此加固（正文见 CONTRACTS.md「构建产物归属与安装回读」）──
# 洞 1（构建号不随 HEAD 推进 ⇒ MIUI 上 `adb install -r` 回 Success 却不落包）：
#   当时 versionName 恒为 `d9a49d8-202611301416`、versionCode 恒为 pubspec 的 `0.1.0+1`，
#   同版本 `-r` 被 PackageManager 静默跳过（lastUpdateTime 一直停在 14:18:55，adb 照样吐 Success）。
#   下一个 agent 为了破局 `adb uninstall` + `pm clear` 了自己的包 → 全新安装连对话框都不出，设备上从此没 app。
#   ⇒ 当时修法是"预留一个 epoch 分钟"（versionCode=那个分钟数，versionName=<git>-<该分钟的 yyyyMMddHHmm>）。
#     它治住了"同版本被跳过"，却把版本变成了**构建的副产品**：号与串都从墙上时钟派生 ⇒ 重跑一次构建就"新出一版"。
#     2026-12-02 实测：同一个 commit `8098209` 一天内被连出三个版本号（29936423→29936547→29936679），
#     versionName 跟着 …-202612021427 / -202612021639 变 —— 机器上、台账里、屏幕上三处从此对不上账。
#   ⇒ 现在（V1）：身份 = **内容的函数**，versionName=`<git7>[-dirty]·<lineId>`、versionCode 从**台账**派生
#     （同一 (commit,dirty,line) 复用台账里的号，新的才「历史最大 + 1」），**身份里没有时钟**；
#     输入未变（构建输入指纹逐字相等）⇒ 不重编、不 mint，日志明说「无需重编：输入未变，复用 <身份>」。
#     「adb 回 Success」不算装成功 —— 装前装后回读**五件套**（身份/号/lastUpdateTime/设备侧字节逐字/前台用户可用性）。
# 洞 2（本脚本第 47 行的 `rm -f "$APK"` 删掉了别人的产物）：
#   `build/app/outputs/flutter-apk/app-debug.apk` 是**两条线共用**的路径，15:02 有人在那儿放了颗
#   sha=2174da99… 的包，被我们按设计 `rm -f` 掉了 —— 对方只能重建才能拿回来。这是我们这条线给别人造成的损失。
#   ⇒ 现在：本文件里**一条 rm 都没有**。现场任何 apk 先按 sha256 + mtime + `aapt dump badging` 的
#     package/versionName + sidecar + ledger 判归属，无论我们的还是陌生的，一律 `mv` 进
#     `build/app/outputs/flutter-apk/quarantine/<时间戳>-<sha8>-<包名>-<tag>-<原名>` 留证据并打印"我移走了谁的什么"。
#
# ── 2026-12-01 洞 3（「智能体、复刻的能力为什么经常打包还会经常丢」）──
#   前五项自证只回答"这颗是我编的、没被换过"，答不出"带了什么能力"。于是 sidecar 多一项 **capability**：
#   由 `scripts/verify_capability_manifest.mjs --emit` 从**构建输入**（Dart 源里的档位注册表 / 工具常量 /
#   装配调用点 / 内置技能清单）算出，**不读 UI 展示** —— 今天那条假开关（屏幕说有、端上没读）就是反面教材。
#   构建完立刻机检：清单缺档位、缺必需工具、skills 注入为 0、versionName 不合身份形状、
#   versionCode 不比 ledger 上一轮大 ⇒ **非零退出**，此时 ON_TRAP 还开着 ⇒ cleanup_on_failure 把产物 **mv 进 quarantine**
#   （半成品留在共用产物路径上比构建失败更危险：它看起来像成功）。
#   顺带堵住"裸 flutter build 绕过入口"：那颗包没有 capability 块，归属判定直接判 foreign（移开，不删）。
#
# ── 2026-12-01 洞 4（两条线共用同一个 checkout、共用同一份 app-debug.apk）──
#   今天为这件事出的四笔账：① 15:02 别人放在共用路径上的产物被我方脚本 `rm`（对方只能重建）；
#   ② 我方把一颗比 HEAD 旧 40 分钟的 app-debug.apk 装上了机；③ 同一颗 app-debug.apk 在我方**两次拷贝之间**
#   被另一条线重编 ⇒ 装到机上的是缺我方这轮代码的包（"能力丢了"的真身）；④ 今天又有一例：构建前把外来产物
#   扫进 quarantine/（处置对，但**它本来就不该和我们抢同一个文件名**）。
#   ⇒ 正解不是"更小心地抢同一颗"，是**我们这条线的产物永远离开共用路径**：
#     · gradle 默认那颗 `src/app/build/app/outputs/flutter-apk/app-debug.apk` 降级为 **scratch（一次性落地区）**：
#       它由 `src/app/android/build.gradle:8` 的 `rootProject.buildDir = "../build"` 硬编码，改它要动 src/app/**
#       （不在本条线改动面内）⇒ 只能接受"gradle 往里写"，**构建完立刻原子 mv 走**；scratch 上的东西一律先当别人的，
#       **只能 mv 进 quarantine，一条 rm 都不许有**，也**永不**作为"要装的那颗"。
#     · 权威产物 = line-scoped 的 `src/app/build/app/outputs/flutter-apk/<lineId>/app-debug.apk`（本线 lineId 缺省 `agent`），
#       搬家靠 **mv（同目录同文件系统 ⇒ rename 原子）+ mv 后 sha256 复核 + 重新 aapt badging**，三关全过才算搬成功；
#       sidecar（六项必备 + authoritativePath/lineId/scratchPath）与 ledger 都记账在权威目录里。
#     · `--verify` / `--install` / `--check` **只认权威那颗**；日志两条路径分开写清（scratch 不是要装的那颗）。
#       今天装错包就是因为日志里只出现了一个路径，下一个 agent 顺手抓了共用那颗。
#     · 一条线一个工作区：`bash scripts/line_workspace.sh ensure <lineId>` 用 `git worktree add` 给那条线单独开目录，
#       从此不在同一个 checkout 里跟别人编（公约正文见 CONTRACTS.md「一条线一个工作区、一条线一颗权威产物」）。
#
# 用法：
#   bash scripts/agent_build.sh [额外的 flutter build 参数…]        # 构建 + 硬校验 + 原子搬进权威目录 + 出自证
#   bash scripts/agent_build.sh --check [apk]                      # 只读校验（不构建/不移/不删/不装），默认就是权威那颗
#   bash scripts/agent_build.sh --paths                            # 只打印两条路径（scratch / 权威），给下一个 agent 对表
#   bash scripts/agent_build.sh --sweep                            # 只做归属判定 + 把现场产物移进 quarantine（不构建）
#   bash scripts/agent_build.sh --verify                           # 不构建，按 sidecar/aapt/ledger 三方核验**权威**产物
#   bash scripts/agent_build.sh --install <adb目标>                # 构建后装到该设备；装前**取证先于动作**，装后回读五件套（含前台用户可用性）
#   bash scripts/agent_build.sh --force-revision "<为什么>"        # 同一身份确实要再出一版：抬一号 + 原因进台账（默认永不 mint 新号）
#   bash scripts/agent_build.sh --reinstall-guide                  # 只打印「-r 被跳过时怎么安全重装」
#
# 环境变量：
#   MB_LINE_ID=agent                          本条线的 id：决定权威目录 …/flutter-apk/<lineId>/（缺省 agent）与 sidecar.lineId
#   MB_BASE_URL=http://100.81.83.59:7900     注入 MUSICBOX_BASE_URL
#   MB_APP_ID_SUFFIX=.mi13                    例外：需要跟别人的包并排时才显式给（显式空串＝就要正式包名）
#   MB_NO_MONOTONIC_CODE=1                    逃生口：本轮不动 versionCode（回到 pubspec 的 flutter.versionCode）
#   FLUTTER=/path/to/flutter   MB_AAPT=/path/to/aapt   MB_ADB=/path/to/adb   MB_TZ=Asia/Shanghai
#   MB_ALLOW_NO_AAPT=1                        明知没 aapt 还要出包（sidecar 会标 unattested，装包侧应当拒装）
#   MB_ALLOW_NO_CAPABILITY=1                  明知算不出/不要能力清单还要出包（sidecar 不带 capability，--check 与装包侧会按陌生产物处置）
#   MB_NO_CAPABILITY_VERIFY=1                 跳过能力清单机检（只留给排障；闸门脚本 verify.sh 不吃这个口子）
#   MB_ALLOW_DIRTY=1                          V4 逃生口：工作区脏（或身份带 -dirty）时仍要装 —— 用了就必须在汇报里申报
#   MB_ALLOW_FRESH_INSTALL=1                  设备上查不到本包时仍要全新安装（先跟设备主人打招呼）
#   MB_DEVICE_TAG=k90                         取证目录里的机器标签（tmp/evidence/<标签>-<身份>/dumpsys-peruser.txt）
#   MB_NO_LAUNCH=1                            装后不由本脚本起 Activity（那"notLaunched"这一项就会按红处理）
#   MB_SCRATCH_DIR_OVERRIDE=/tmp/xxx          只给自测用：把 scratch 现场挪走（**不许**用它绕开归属判定）
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$ROOT/src/app"
FLUTTER="${FLUTTER:-$HOME/flutter/bin/flutter}"
SCRIPT_VERSION="2026-12-01.r3"

# shellcheck source=mb_apk_identity.sh
source "$(dirname "${BASH_SOURCE[0]}")/mb_apk_identity.sh"
export MB_PROJECT_ROOT="$ROOT"

log() { printf '%s\n' "$*"; }
die() { printf '✗ %s\n' "${1:-失败}" >&2; exit "${2:-1}"; }

# ── 两条产物路径：一条共用（scratch）、一条本条线独占（权威）。**永远分清，别混称。** ──────────
# scratch = gradle/flutter 硬编码的落包地（`src/app/android/build.gradle:8` 的 rootProject.buildDir，
#   改它要动 src/app/** —— 不在本条线改动面里）。两条线共用它 ⇒ 谁都可以往那儿放包，15:02 被我们 rm 掉的就是它，
#   今天下午"同一颗在我两次拷贝之间被别人重编"的也是它。⇒ **降级为一次性落地区**：gradle 往里写，我们 mv 走，
#   永不把它当"要装的那颗"，也永不与别人争它；上面出现的东西一律先当别人的 —— **只能 mv，不能 rm**。
# 权威 = line-scoped 的 `…/flutter-apk/<lineId>/app-debug.apk`（+ 同目录 sidecar + ledger）。
#   只有唯一入口在 sha256 复核通过后原子 mv 进去的那一颗算我们这条线的产物；**校验 / 安装 / 自证只认这颗**。
LINE_ID="$(mb_valid_line_id "${MB_LINE_ID-agent}" 2>/dev/null)" || LINE_ID=""
[ -n "$LINE_ID" ] || die "MB_LINE_ID 非法（${MB_LINE_ID:-}）：只许 字母/数字 开头 + 字母/数字/._- ，长 1–32" 2
export MB_LINE_ID="$LINE_ID"
SCRATCH_DIR="$(mb_scratch_dir)"
SCRATCH_APK="$(mb_scratch_apk)"                       # gradle 落地区里那颗：**不是**要装的那颗
APK="$(mb_line_apk)"                                   # 权威产物：唯一"要装的那颗"
SIDECAR="$(mb_sidecar_path "$APK")"
QUARANTINE="$(mb_scratch_quarantine)"                  # 共用现场留证处（已有内容一件不删）
LINE_QUARANTINE="$(mb_line_quarantine)"                # 权威目录上冒出来的东西留证处
LEDGER="$(mb_line_ledger)"                             # 本条线账本（单调性的正账）
SHARED_LEDGER="$(mb_shared_ledger)"                    # 2026-11-30 起共用路径上的历史账本：**只读**，只用来托住下限
LOCK_SCRATCH="$(mb_scratch_lock)"
LOCK_LINE="$(mb_line_lock)"

# ── 参数 ─────────────────────────────────────────────────────────────────────
MODE="build"; INSTALL_TARGET=""; CHECK_APK=""; CHECK_GIVEN=0; FLUTTER_ARGS=(); POSITIONAL=(); FORCE_REVISION=""
while [ $# -gt 0 ]; do
  case "$1" in
    --check|--dry-run) MODE="check"; shift ;;
    --sweep)           MODE="sweep"; shift ;;
    --verify)          MODE="verify"; shift ;;
    --paths)           MODE="paths"; shift ;;
    --reinstall-guide) MODE="guide"; shift ;;
    --install)         INSTALL_TARGET="${2:-}"; [ -n "$INSTALL_TARGET" ] || { echo "✗ --install 要带 adb 目标（IP:5555 或序列号，型号名不能当 -s 参数）" >&2; exit 2; }; shift 2 ;;
    --apk)             CHECK_APK="${2:-}"; [ -n "$CHECK_APK" ] || { echo "✗ --apk 要带路径" >&2; exit 2; }; CHECK_GIVEN=1; shift 2 ;;
    --force-revision)  FORCE_REVISION="${2:-}"; [ -n "$FORCE_REVISION" ] || { echo "✗ --force-revision 必须带**原因**（同一身份为什么要再出一版；原因会写进台账，事后查得到是谁抬的号）" >&2; exit 2; }; shift 2 ;;
    --line-id)         LINE_ID="$(mb_valid_line_id "${2:-}")" || { echo "✗ --line-id 非法（${2:-}）" >&2; exit 2; }; export MB_LINE_ID="$LINE_ID"
                       APK="$(mb_line_apk)"; SIDECAR="$(mb_sidecar_path "$APK")"; QUARANTINE="$(mb_scratch_quarantine)"
                       LINE_QUARANTINE="$(mb_line_quarantine)"; LEDGER="$(mb_line_ledger)"; LOCK_LINE="$(mb_line_lock)"
                       shift 2 ;;
    -h|--help)         MODE="help"; shift ;;
    *)                 POSITIONAL+=("$1"); shift ;;
  esac
done
# 位置参数：--check 吃它当"要核的那颗"（不指就只认权威那颗）；其余模式下它们是 flutter build 的参数。
# 老版本只认 --apk，`--check <path>` 的位置参数被当成 flutter 参数吞掉 ⇒ 你指谁都照样去核权威那颗并回绿，
# 那是个会骗人的只读命令，比没有更坏 —— 现在按表面意思办。
if [ "${#POSITIONAL[@]}" -gt 0 ]; then
  if [ "$MODE" = check ]; then
    CHECK_APK="${POSITIONAL[0]}"; CHECK_GIVEN=1
    [ "${#POSITIONAL[@]}" -le 1 ] || die "--check 只收一个 apk 路径（多出来的 ${POSITIONAL[*]:1} 不知道要干什么）" 2
  else
    FLUTTER_ARGS+=("${POSITIONAL[@]}")
  fi
fi
[ -n "$CHECK_APK" ] || CHECK_APK="$APK"
# --verify / --install 没有"核哪颗"的余地：只认权威那颗。想核别的请用 --check（它会明确告诉你那不是权威）。
if [ "$MODE" = verify ] && [ "$CHECK_GIVEN" = 1 ] && [ "$CHECK_APK" != "$APK" ]; then
  die "--verify 只认本条线的权威产物 $APK（你给的是 $CHECK_APK）。要取证别的文件请用 --check <路径>，它会明说那不是权威。" 2
fi

reinstall_guide() {
  # **heredoc 必须加引号**（<<'GUIDE'）：这段是指引文本，里面有 `adb install -r -d`、$(date …) 这些**要给人照抄**的字面量。
  # 第一版写成不带引号的 <<GUIDE，结果本机当场把 `pm clear` 和 `adb install -r -d` 当命令执行了一遍
  # （adb 那次因为"more than one device"没指定目标而失败，等于差点在无监护下往测试机上装包）。
  # 包名用 @PKG@ 占位，sed 替换 —— 这样正文里的 $ 与反引号全是字面量。
  cat <<'GUIDE' | sed "s|@PKG@|$EXPECTED_PACKAGE|g"
── 「adb install -r 回了 Success 但设备上没变」的安全处置 ──────────────────────────
  0) 先证明到底装没装进去 —— **adb 的 Success 不算数**（同版本 -r 会被静默跳过却照样回 Success）：
       adb -s <目标> shell dumpsys package @PKG@ | grep -E 'versionName=|lastUpdateTime=|versionCode='
     两样都要看：versionName 是不是你要的那一轮，lastUpdateTime 有没有比装之前**变大**。
  1) 首选：换身份重编再 -r。**同一份内容重跑本脚本不会换号**（V1：号从台账派生，输入未变就复用），
     所以要出"另一版"必须显式 `--force-revision "<为什么>"`（抬一号并把原因写进台账，事后可查是谁抬的）。
     真换了代码就直接 `bash scripts/agent_build.sh` —— 身份自然不同，正常流程撞不到"同版本被跳过"。
  2) 只有在设备上躺着一颗**来路不明**的包（包名对但 sidecar 对不上 / sha 对不上，本脚本会打印判定）时才考虑先卸后装。
     ⚠️ uninstall 会连带删掉该包的全部本地数据：shared_preferences 里的 identity_device_key（这台机的游客身份）、
        服务器地址、登录态、草稿，一并没了。pm clear 同样清数据。**动手前必须先告知设备的主人/老板并取得同意**，
        不许下一个 agent 又自己去 adb uninstall 了事 —— 今天下午就是这么把小米13 上的 app 弄没的（卸完连对话框都不出）。
  3) 真要卸，先取证再卸（这两行输出贴进汇报，事后才能对账）：
       adb -s <目标> shell dumpsys package @PKG@ > /tmp/pre-uninstall-时间戳.txt
       adb -s <目标> shell pm path @PKG@
  4) 装完必须回读双确认（versionName 逐字相等 + lastUpdateTime 变大），本脚本 --install 已内置这条：
       adb -s <目标> install -r <apk>
       adb -s <目标> shell dumpsys package @PKG@ | grep -E 'versionName=|lastUpdateTime='
  5) 同签名但被判定降级（INSTALL_FAILED_VERSION_DOWNGRADE）时：debug 包可以 adb install -r -d（-d 允许降级），
     别拿它当常态 —— 那说明设备上那颗的身份比我们的新，先查是谁装的。
GUIDE
}

if [ "$MODE" = help ]; then sed -n '1,71p' "${BASH_SOURCE[0]}"; exit 0; fi
if [ "$MODE" = paths ]; then mb_print_paths "· 本条线两条产物路径（**别抓错**：只有权威那颗是要装的）："; exit 0; fi

# ── 一条线一个包名：缺省 .agent（${VAR-default} 而非 ${VAR:-default} ——
# 显式给空串是"我就是要正式包名"的有意的例外，不该被静悄悄改回 .agent）。
SUFFIX="${MB_APP_ID_SUFFIX-.agent}"
export MB_APP_ID_SUFFIX="$SUFFIX"
EXPECTED_PACKAGE="com.musicbox.musicbox${SUFFIX}"
# 包名是编译期注入（--dart-define=MB_APP_ID），所以它**是**构建输入的一部分：三条路径（build / --check /
# --verify --install）必须在**同一个上下文**里算构建输入指纹，否则同一个 commit 在不同模式下量出两个数，
# "输入未变"这件事就成了看运气的判词（2026-12-02 实测踩过：--check 打出 b417f8e5…、构建侧是 2b9ec75d…）。
export MB_APP_ID="$EXPECTED_PACKAGE"

log "· 入口 $SCRIPT_VERSION ｜ 模式=$MODE ｜ 线=$LINE_ID ｜ 包名=$EXPECTED_PACKAGE"
log "  权威产物（**只认这颗**，校验/安装/自证都以它为准）：$APK"
log "  scratch（gradle 落地区，两条线共用，**不是要装的那颗**）：$SCRATCH_APK"
log "  权威 sidecar / ledger ：$(mb_sidecar_path "$APK") ／ $LEDGER"
log "  quarantine（只 mv 不 rm）：$QUARANTINE ／ $LINE_QUARANTINE"

# 没 aapt 就读不出包体真值 —— 老脚本在这种情况下静默跳过包名校验（本机的 ANDROID_HOME 是空的、
# aapt 实际躺在 ~/android-sdk/build-tools/<版本>/aapt，那三行候选一条都没命中过）。现在判硬失败。
AAPT_BIN="$(mb_resolve_aapt "$APP_DIR/android/local.properties" || true)"
export MB_PROJECT_ROOT="$ROOT" MB_LOCAL_PROPERTIES="$APP_DIR/android/local.properties" MB_AAPT_BIN="$AAPT_BIN"
if [ -z "$AAPT_BIN" ]; then
  if [ "${MB_ALLOW_NO_AAPT:-0}" = "1" ]; then
    log "⚠ 找不到 aapt，且 MB_ALLOW_NO_AAPT=1 —— 本轮产物**无法自证**，sidecar 会标 unattested；下游按规矩应当拒装。"
  else
    die "找不到 aapt（badging 是包名/versionName 的唯一真值来源，没有它就无法证明"装的是刚编的那一颗"）。给 MB_AAPT=/path/to/aapt 再跑；确认知道自己在干什么才用 MB_ALLOW_NO_AAPT=1。" 2
  fi
else
  log "· aapt：$AAPT_BIN"
fi

[ "$MODE" = guide ] && { reinstall_guide; exit 0; }

# ── 路径自检：本脚本只可能动这两条路径，别的 apk 一律不碰 ────────────────────
case "$APK" in
  "$SCRATCH_DIR"/"$LINE_ID"/app-debug.apk) ;;   # 权威：line-scoped，本条线独占
  *) die "权威产物路径不对劲，拒绝动手：$APK（应为 $SCRATCH_DIR/$LINE_ID/app-debug.apk）" 2 ;;
esac
case "$SCRATCH_APK" in
  "$SCRATCH_DIR"/app-debug.apk) ;;              # scratch：gradle 落地区，只许 mv 走，不许当权威
  *) die "scratch 路径不对劲，拒绝动手：$SCRATCH_APK" 2 ;;
esac
[ "$APK" != "$SCRATCH_APK" ] || die "权威路径与 scratch 撞在同一颗上（lineId 不能是空/点）：$APK" 2
if [ ! -x "$FLUTTER" ]; then die "找不到 flutter（$FLUTTER）。给 FLUTTER=/path/to/flutter 再跑。" 2; fi

# ── 失败即移开：僵尸产物比构建失败更危险 ────────────────────────────────────
# 2026-11-30 实测：gradle 构建失败后 build/ 里躺着当天 00:49 的陈旧 apk（.ag9/0.1.0），
# 差一点被当成本轮产物装上小米13。构建失败是好事，僵尸产物才是事故 —— 它看起来像成功。
# 2026-12-01：失败时**两条路径都要扫** —— 搬家之前死在 scratch，搬家之后死在权威目录，
# 哪一处留下僵尸都会冒充本轮产物。两处各归各的 quarantine，**全部 mv，一条 rm 都没有**。
ON_TRAP=0
cleanup_on_failure() {
  local code="$1"; [ "$ON_TRAP" = 1 ] || return 0; ON_TRAP=0
  [ "$code" = 0 ] && return 0
  local f q moved=0
  for f in "$APK" "$SCRATCH_APK"; do
    [ -e "$f" ] || continue
    q="$LINE_QUARANTINE"; [ "$f" = "$SCRATCH_APK" ] && q="$QUARANTINE"
    printf '✗ 本轮以 %s 退出：把这次留在 %s 的产物**移开**（不是删除）到 quarantine，防它冒充本轮产物\n' "$code" "$f" >&2
    mb_classify "$f" "$EXPECTED_PACKAGE" "$LEDGER" "$SHARED_LEDGER" || true
    mb_quarantine "$f" "$q" "failed-build-rc$code" "${MB_OWN_VERDICT:-unknown}" \
      "构建非零退出（rc=$code），本轮产物不许留在任何产物路径上（scratch 与权威都不行）" >&2 || true
    moved=1
  done
  [ "$moved" = 1 ] || printf '· 本轮没在两条产物路径上留下文件（构建没跑到出包那一步）\n' >&2
  printf '✗ 本轮没有可用产物。证据都在 quarantine（只移不删）：%s ／ %s\n' "$QUARANTINE" "$LINE_QUARANTINE" >&2
  mb_unlock || true
}
ON_TRAP=0

# ─────────────────────────────────────────────────────────────────────────────
# 模式一：只读校验（不构建、不移、不删、不装）—— 谁都可以拿它自查
# ─────────────────────────────────────────────────────────────────────────────
run_check() {
  local target="${1:-$APK}" rc=0 authoritative=1
  # ── 先认路径再认内容：今天装错包不是判定时看错了 sha，是**抓错了文件**。
  #    所以 --check 第一件事就是说清"我现在看的是哪一颗、它是不是权威那颗"。
  local abs_target
  case "$target" in
    /*) abs_target="$target" ;;
    *)  abs_target="$PWD/$target" ;;
  esac
  # 规范化（不要求目录已存在 —— 首次构建前 --check 也要能认出"我给的这条路径就是权威那颗"）
  abs_target="$(printf '%s' "$abs_target" | sed 's#/\./#/#g; s#/\{2,\}#/#g')"
  [ "$abs_target" = "$APK" ] || authoritative=0
  log "── 只读校验（一个字节都不改）：$target ──────────────────────────────"
  log "· 权威产物（这条线只认这颗）：$APK"
  log "· scratch（共用落地区）    ：$SCRATCH_APK"
  if [ "$authoritative" = 0 ]; then
    log "⚠ 你给的不是本条线的权威产物（lineId=${LINE_ID}，权威在 $SCRATCH_DIR/$LINE_ID/）。"
    if [ "$abs_target" = "$SCRATCH_APK" ]; then
      log "  这颗躺在 **gradle 落地区（两条线共用）**：它可能随时被另一条线重编/覆盖 —— 今天"两次拷贝之间被别人重编"就是它。"
    fi
    log "  下面照样只读判定（取证用），但**这一项判红**：共用 scratch 上的那颗永不许拿去装，装包只认 $APK。"
    rc=1
  fi
  # scratch 现场如实报一句（只读，不搬不删）—— 让下一个 agent 知道"共用那颗还在，但它不是权威"
  if [ -e "$SCRATCH_APK" ]; then
    mb_classify "$SCRATCH_APK" "$EXPECTED_PACKAGE" "$LEDGER" "$SHARED_LEDGER" || true
    log "· scratch 现场（**不是要装的那颗**，本脚本不动它）：sha256=${MB_OWN_SHA:-读不出} mtime=${MB_OWN_MTIME_ISO:-?} package=${MB_OWN_PACKAGE:-读不出} versionName=${MB_OWN_VERSION_NAME:-读不出} 归属=${MB_OWN_VERDICT:-?}"
    if [ "$(mb_sidecar_get "$(mb_sidecar_path "$SCRATCH_APK")" authoritativePath || true)" = "$APK" ]; then
      log "  （它的 sidecar 自证的权威位置正是 $APK —— 说明这颗是搬家前的落地产物，权威目录里那颗才是它该躺的地方）"
    fi
  else
    log "· scratch 现场：$SCRATCH_APK 没有文件（正常 —— 我们编完就 mv 走了）"
  fi
  local git dirty_flag fp next_vn next_vc next_src
  git="$(mb_git_short "$ROOT")"
  dirty_flag=0; GIT_DIRTY_VIEW="$(mb_git_dirty_count "$ROOT")" || GIT_DIRTY_VIEW=""
  [ -n "$GIT_DIRTY_VIEW" ] && [ "$GIT_DIRTY_VIEW" != "0" ] && dirty_flag=1
  export MB_PROJECT_ROOT="$ROOT" MB_FLUTTER_ARGS_FOR_FINGERPRINT="${FLUTTER_ARGS[*]:-}"
  log "· 身份规则（V1 + V1 补，2026-12-02 起）：versionName = <git 短哈希>$([ "$dirty_flag" = 1 ] && echo '[-dirty+<构建输入指纹前 6 位>]')·<lineId>  ← **身份里没有时钟**"
  log "            脏树为什么并 +fp6（lead 拍板）：(commit, dirty, lineId) 对\"内容变了\"不敏感 —— 今天实测同一身份两个 sha、屏上完全同名，"
  log "            人工验收机拿到哪一颗没人知道。**不靠 --force-revision 手工抬号遮**：内容变了身份就变，号跟着台账走。"
  log "            versionCode = 台账派生的确定性整数：同一 (commit, dirty, 指纹, lineId) 复用台账里的号；新的才「历史最大 + 1」"
  log "            时间只进 sidecar/ledger 的审计字段（builtAt/mintedAt/登记时间），永不进身份、永不进号的算法"
  if fp="$(mb_build_input_fingerprint_hex 2>/dev/null)"; then
    # 预览也算 +fp6：脏树不给指纹就派生不出身份（宁可打 ? 也不发一颗屏上分不出的同名身份）
    next_vn="$(mb_identity_of "$git" "$dirty_flag" "$LINE_ID" "$fp" 2>/dev/null)" || next_vn="?"
    next_src="$(mb_ledger_code_of_identity "$next_vn" "$LEDGER" "$SHARED_LEDGER" 2>/dev/null)" && next_vc="$next_src（复用）" || {
      next_vc="$(( $(mb_ledger_max_code "$LEDGER" "$SHARED_LEDGER") + 1 ))（新发）"; }
    log "· 下一轮将要用的身份：$next_vn  (versionCode=$next_vc, git=$git, dirty=$dirty_flag)"
    log "· 构建输入指纹（本轮现算）：$fp"
    if [ -f "$APK" ]; then
      have_fp="$(mb_sidecar_get "$(mb_sidecar_path "$APK")" buildInputFingerprint || true)"
      have_vn="$(mb_sidecar_get "$(mb_sidecar_path "$APK")" versionName || true)"
      if [ -n "$have_fp" ] && [ "$have_fp" = "$fp" ] && [ "$have_vn" = "$next_vn" ]; then
        log "  ⇒ 权威产物（$have_vn）的输入指纹与本轮逐字相等 ⇒ 下一轮构建会走「无需重编：输入未变，复用 $next_vn」"
      else
        log "  ⇒ 与权威产物（${have_vn:-无}，指纹 ${have_fp:-没有这一项}）不同 ⇒ 下一轮会重编（身份或内容变了）"
      fi
    fi
  else
    log "! 构建输入指纹算不出来（node/能力清单脚本不可用）⇒「输入未变」这件事**没法判**，下一轮只能重编（这是「没查」，不是「查过是绿的」）"
  fi
  if [ -f "$LEDGER" ]; then
    log "· ledger（本条线）：$LEDGER（历史最大号=$(mb_ledger_max_code "$LEDGER")，共 $(grep -cv '^#' "$LEDGER" 2>/dev/null || echo 0) 行）"
    mb_ledger_audit "$LEDGER" || rc=1
  else
    log "· ledger（本条线）：还没有（$LEDGER 不存在）—— 首次构建后生成"
  fi
  if [ -f "$SHARED_LEDGER" ]; then
    log "· ledger（共用 scratch 上的历史账本，**只读**）：$SHARED_LEDGER 历史最大号=$(mb_ledger_max_code "$SHARED_LEDGER") —— 派生号时与本轮账本一起托住下限，换目录不会让 versionCode 倒退"
  fi
  local q
  for q in "$QUARANTINE" "$LINE_QUARANTINE"; do
    if [ -d "$q" ]; then
      log "· quarantine $q 现有留证 $(ls -1 "$q" 2>/dev/null | wc -l) 件（只移不删，删它们得由人来做）："
      ls -1 "$q" 2>/dev/null | tail -10 | sed 's/^/    /'
    fi
  done
  if [ ! -f "$target" ]; then
    log "· 产物：$target 不存在 —— 没有可核验的包（构建没跑或已被移开）"
    if [ "$authoritative" = 1 ]; then rc=1; log "✗ 权威产物不在：不许退回去抓共用那颗，重新走唯一入口出包"; fi
    return "$rc"
  fi
  mb_classify "$target" "$EXPECTED_PACKAGE" "$LEDGER" "$SHARED_LEDGER" || rc=$?
  log "· 归属判定：${MB_OWN_VERDICT} ｜ ${MB_OWN_REASON}"
  if [ -n "${MB_OWN_PATH_DRIFT:-}" ]; then log "✗ 位置漂移：${MB_OWN_PATH_DRIFT}"; rc=1; fi
  log "  sha256      : ${MB_OWN_SHA:-?}"
  log "  mtime       : ${MB_OWN_MTIME_ISO:-?} (${MB_OWN_MTIME:-?})"
  log "  aapt package: ${MB_OWN_PACKAGE:-?}"
  log "  aapt version: ${MB_OWN_VERSION_NAME:-?} (versionCode=${MB_OWN_VERSION_CODE:-?})"
  local sc="${MB_OWN_SIDECAR:-}"
  if [ -f "${sc:-/nonexistent}" ]; then
    log "  sidecar     : $sc"
    sed 's/^/    /' "$sc"
    local sv sp scode em
    sv="$(mb_sidecar_get "$sc" versionName || true)"; sp="$(mb_sidecar_get "$sc" package || true)"
    scode="$(mb_sidecar_get "$sc" versionCode || true)"; em="$(mb_sidecar_get "$sc" epochMinute || true)"
    # sidecar 与 aapt 实况逐项对（"文件名对得上、内容被换过"就死在这一条）
    [ "${MB_OWN_VERSION_NAME:-}" = "$sv" ] || { log "✗ sidecar.versionName($sv) != aapt(${MB_OWN_VERSION_NAME:-})"; rc=1; }
    [ "${MB_OWN_PACKAGE:-}" = "$sp" ] || { log "✗ sidecar.package($sp) != aapt(${MB_OWN_PACKAGE:-})"; rc=1; }
    [ "${MB_OWN_VERSION_CODE:-}" = "$scode" ] || { log "✗ sidecar.versionCode($scode) != aapt(${MB_OWN_VERSION_CODE:-})"; rc=1; }
    # ── 身份不变量（V1：身份是**内容的函数**，两种形状分开验，不许混着放行）───────────
    # ① legacy 产物（`<git>-<12 位分钟戳>`，2026-12-02 之前那批）：继续验老恒等式 versionCode*60==epoch(戳)。
    #    那批产物的号与串本就同源于一个预留分钟，验不过就是红 —— 换算法不许把旧产物的验货标准一起放松。
    # ② 新产物（`<git7>[-dirty]·<lineId>`）：**身份里不许出现时间戳**，且 versionCode 必须等于**台账里为该身份
    #    登记的那一个号**（号从台账来、不从墙钟来）。这条就是「一个 commit 只该有一个号」的机检面 ——
    #    今天 `8098209` 被连出 29936423→29936547→29936679 三个号，就是没有这一条。
    if [ -n "${MB_OWN_VERSION_NAME:-}" ] && [ "$MB_OWN_VERSION_NAME" != "unknown-unknown" ]; then
      local stamp m2 ledger_code
      if mb_is_legacy_identity "$MB_OWN_VERSION_NAME"; then
        stamp="${MB_OWN_VERSION_NAME#*-}"
        if m2="$(mb_minute_of_stamp "$stamp")"; then
          [ "$m2" = "${scode:-}" ] || { log "✗ 恒等式不成立（legacy）：versionCode=$scode 但 versionName 戳解出 $m2"; rc=1; }
          [ "$m2" = "${em:-}" ] || { log "✗ 恒等式不成立（legacy）：sidecar.epochMinute=$em 与 versionName 戳 $m2 不符"; rc=1; }
        else log "✗ legacy 产物的 12 位戳解不出时刻：$stamp"; rc=1; fi
      elif printf '%s' "$MB_OWN_VERSION_NAME" | grep -qE "$MB_ID_RE_CANON"; then
        if printf '%s' "$MB_OWN_VERSION_NAME" | grep -qE '[0-9]{8,}'; then
          log "✗ 身份里带 ≥8 位连续数字（时间戳混进身份了，V1 禁止）：$MB_OWN_VERSION_NAME"; rc=1
        fi
        ledger_code="$(mb_ledger_code_of_identity "$MB_OWN_VERSION_NAME" "$LEDGER" "$SHARED_LEDGER" 2>/dev/null || true)"
        [ -n "$ledger_code" ] || { log "✗ 台账里没有身份「$MB_OWN_VERSION_NAME」的登记 —— 没登记的号不许上岗（$LEDGER）"; rc=1; }
        [ "${scode:-}" = "$ledger_code" ] || { log "✗ sidecar.versionCode=$scode 而台账为这个身份登记的号是 ${ledger_code:-无} —— 号与串不同源，一定有人在别处另算了身份"; rc=1; }
        local ssrc sfp
        ssrc="$(mb_sidecar_get "$sc" identitySource || true)"; sfp="$(mb_sidecar_get "$sc" buildInputFingerprint || true)"
        case "$ssrc" in reuse|mint|forced) : ;; *) log "✗ sidecar 缺 identitySource（reuse|mint|forced）—— 说不出「这个号从台账哪里来」的产物不予采信"; rc=1 ;; esac
        printf '%s' "${sfp:-}" | grep -qE '^[0-9a-f]{64}$' || { log "✗ sidecar 缺 buildInputFingerprint（64 位十六进制）—— 没有它就没有「输入未变 ⇒ 复用」这件事"; rc=1; }
      else
        log "✗ versionName=$MB_OWN_VERSION_NAME 既不合新身份形状也不合 legacy 形状 —— 不是本入口派生的身份"; rc=1
      fi
    fi
    local ssha; ssha="$(mb_sidecar_get "$sc" sha256 || true)"
    [ "${MB_OWN_SHA:-}" = "$ssha" ] || { log "✗ sidecar.sha256($ssha) != 实测(${MB_OWN_SHA:-}) —— **内容被换过**，这颗不许装"; rc=1; }
    [ -n "$(mb_sidecar_get "$sc" gitHead || true)" ] || { log "✗ sidecar 缺 gitHead（六项必备：sha256/versionName/package/mtime/gitHead/capability）"; rc=1; }
    # 能力自证块：老板那条「能力为什么经常打包还会丢」在 --check 这一侧也要查得到，
    # 否则"别人手搓一份 sidecar"或"裸 flutter build 之后补个 json"就能混过归属判定。
    if ! mb_sidecar_has_field "$sc" capability; then
      log "✗ sidecar 缺 capability 块 —— 这颗包证明不了自己带了智能体/复刻/那几把工具，按陌生产物处置（移开留证，不删）"
      rc=1
    else
      log "  capability  : 有（下面跑机检逐项对）"
    fi
  else
    log "  sidecar     : 无（${sc:-?}）—— 没有自证的包一律按陌生产物处置"
    [ "$MB_OWN_VERDICT" = "ours" ] && rc=1
  fi
  # 机检能力清单（有 node 才跑；没 node 只提示，不算通过 —— "只是没查"不等于"查过是绿的"）。
  if [ -f "$sc" ]; then
    local crc=0
    mb_capability_verify "$target" "$EXPECTED_PACKAGE" "$sc" "$LEDGER" || crc=$?
    if [ "$crc" = 127 ]; then
      log "! 没有 node，能力清单没查过 —— 这一项是【未验】，不是通过"
    elif [ "$crc" != 0 ]; then
      log "✗ 能力清单机检不过（rc=$crc）：这一轮不许上岗"
      rc=1
    fi
  fi
  if [ "$rc" = 0 ]; then
    log "✓ 校验通过（权威那颗）：包体实况 == sidecar == ledger，可以按 --install 装（装完还要回读 dumpsys）"
    log "  核验的是 $target"
  else
    log "✗ 校验不过（rc=$rc）：这颗包不许往设备上装。按上面打印的归属判定处置（移开留证，别删）。"
    log "  记住：装包只认权威产物 $APK；共用 scratch（$SCRATCH_APK）上出现的一律先当别人的。"
  fi
  return "$rc"
}

# ─────────────────────────────────────────────────────────────────────────────
# 归属清扫：把两个产物区域里当前的东西**移开留证**（永不 rm）
# ─────────────────────────────────────────────────────────────────────────────
# 两个区域各有各的账，别混：
#   scratch（$SCRATCH_DIR，两条线共用）：gradle 落地区。上面出现的任何东西都**先当别人的**——
#     包括 15:02 那种别人刚放的包。处置只有一种：mv 进 $QUARANTINE 留证。**一条 rm 都没有。**
#   权威目录（$(dirname "$APK")，本条线独占）：只该有唯一入口 mv 进去的那一颗 + 它的 sidecar。
#     上一轮的僵尸、别人手放进来的、裸 flutter build 补不出来的一颗，都 mv 进 $LINE_QUARANTINE。
sweep_zone() {  # <scratch|line> <tag>
  local zone="$1" tag="$2" apk q dir moved=0 f rc=0
  if [ "$zone" = scratch ]; then
    apk="$SCRATCH_APK"; q="$QUARANTINE"; dir="$SCRATCH_DIR"
  else
    apk="$APK"; q="$LINE_QUARANTINE"; dir="$(dirname "$APK")"
  fi
  log "· 清扫区域【$zone】：$dir（留证去处 $q；本脚本在此**只 mv，不 rm**）"
  # ① 该区域的主产物（含它的 sidecar 一起走）
  if [ -e "$apk" ] || [ -e "$(mb_sidecar_path "$apk")" ]; then
    rc=0
    mb_classify "$apk" "$EXPECTED_PACKAGE" "$LEDGER" "$SHARED_LEDGER" || rc=$?
    local verdict="${MB_OWN_VERDICT:-unreadable}" reason="${MB_OWN_REASON:-未判定}"
    log "    现场产物：$apk"
    log "    size=$(stat -c %s "$apk" 2>/dev/null || echo '?') bytes  sha256=${MB_OWN_SHA:-无}  mtime=${MB_OWN_MTIME_ISO:-无}"
    log "    package=${MB_OWN_PACKAGE:-读不出}  versionName=${MB_OWN_VERSION_NAME:-读不出}  versionCode=${MB_OWN_VERSION_CODE:-读不出}"
    log "    归属=$verdict ｜ $reason"
    [ -n "${MB_OWN_PATH_DRIFT:-}" ] && log "    位置漂移：${MB_OWN_PATH_DRIFT}"
    if [ "$zone" = scratch ]; then
      log "    ⚠ 这是**共用落地区**上的东西 —— 一律先当别人的：**不删**，mv 进 quarantine 留证据（谁的东西、什么内容，全留在盘上可追）"
    elif [ "$verdict" = "foreign" ] || [ "$verdict" = "unreadable" ]; then
      log "    ⚠ 权威目录里躺着一条线之外的产物 —— **不删**，mv 进 quarantine 留证据"
    else
      log "    本条线上一轮的权威产物 —— 同样只移不删（留着对账，也防它冒充本轮产物）"
    fi
    mb_quarantine "$apk" "$q" "$tag-$zone-$verdict" "$verdict" "$reason" || return 1
    moved=1
  fi
  # ② 该目录里其它 apk（别人放的、我们上上轮漏的，一并留证；release 那颗不归本脚本管，不动）
  while IFS= read -r f; do
    [ "$(basename "$f")" = "app-debug.apk" ] && continue
    case "$(basename "$f")" in app-release*.apk|*.aab) continue ;; esac
    mb_classify "$f" "$EXPECTED_PACKAGE" "$LEDGER" "$SHARED_LEDGER" || true
    log "    同目录异物：$f → 归属=${MB_OWN_VERDICT:-?} package=${MB_OWN_PACKAGE:-读不出} versionName=${MB_OWN_VERSION_NAME:-读不出}"
    mb_quarantine "$f" "$q" "$tag-$zone-stray-${MB_OWN_VERDICT:-unknown}" "${MB_OWN_VERDICT:-foreign}" "${MB_OWN_REASON:-}" || return 1
    moved=1
  done < <(find "$dir" -maxdepth 1 -type f -name '*.apk' 2>/dev/null)
  # ③ 没主的 sidecar（apk 已经被别人拷走、只剩自证文件）也收走，免得它日后给别人的包"作证"
  while IFS= read -r f; do
    [ -f "${f%.manifest.json}" ] && continue
    log "    孤儿 sidecar：$f（它作证的 apk 已不在原地）→ 一并 mv 进 quarantine"
    MB_OWN_PACKAGE=""   # 别让上一次 classify 的包名混进留证文件名（读不出就写 nopath，不写假的）
    mb_quarantine "$f" "$q" "$tag-$zone-orphan-sidecar" "foreign" "它作证的 apk 已不在这个区域，留着只会被别人拿去配" || return 1
    moved=1
  done < <(find "$dir" -maxdepth 1 -type f -name '*.apk.manifest.json' 2>/dev/null)
  [ "$moved" = 1 ] || log "    干净：$dir 没有需要移开的产物"
  return 0
}
sweep_outputs() {  # <tag>
  local tag="${1:-pre-build}"
  sweep_zone scratch "$tag" || return 1
  sweep_zone line   "$tag" || return 1
  return 0
}

# ─────────────────────────────────────────────────────────────────────────────
# 设备侧回读：adb 的 Success 不算装成功
# ─────────────────────────────────────────────────────────────────────────────
ADB_BIN="${MB_ADB:-adb}"
MACHINE_TAG="${MB_DEVICE_TAG:-$(printf '%s' "${INSTALL_TARGET:-device}" | tr -c 'A-Za-z0-9._-' '-')}"
device_dumpsys() { "$ADB_BIN" -s "$1" shell dumpsys package "$EXPECTED_PACKAGE" 2>&1; }
# ⚠ 历史真相（新契约条里钉着，别改口）：老回读只有这一条 grep，且**只喂**
#   `versionName=|versionCode=|lastUpdateTime=` —— `User 0:` / `User 10:` 从未进过 pattern、也从未进过任何变量，
#   所以"三项全绿而前台用户 installed=false"时它**必然**回绿。下面那条 device_grep_peruser 就是补的这个洞。
device_grep() { printf '%s\n' "$1" | grep -E "$2" | head -5; }
# 补上的那条：per-user 行以前**看不见**，现在单独捞出来原样打印 + 交给唯一那份解析（mb_peruser_*）
device_grep_peruser() { printf '%s\n' "$1" | grep -E '^[[:space:]]*User [0-9]+:' | head -20; }
# 设备侧起我们自己的 Activity（V3 的"真跑得起来"要的就是这个；只碰本条线这颗包，永不碰别人的）
device_launch() {  # <target> → 0=起动了
  local target="$1" out
  out="$("$ADB_BIN" -s "$target" shell monkey -p "$EXPECTED_PACKAGE" -c android.intent.category.LAUNCHER 1 2>&1 | tr -d '\r' | tail -3)"
  printf '%s\n' "$out" | sed 's/^/    /'
  printf '%s\n' "$out" | grep -qiE 'Events injected: 1|Success'
}
device_focus() { "$ADB_BIN" -s "$1" shell "dumpsys window | grep -m1 mCurrentFocus" 2>&1 | tr -d '\r'; }

verify_install() {  # <target> <期望versionName> <期望versionCode>
  local target="$1" want_vn="$2" want_vc="$3"
  command -v "$ADB_BIN" >/dev/null 2>&1 || die "找不到 adb（$ADB_BIN；MB_ADB=/path/to/adb 可指定）" 2
  local state; state="$("$ADB_BIN" -s "$target" get-state 2>&1 | tr -d '\r')" || true
  [ "$state" = "device" ] || die "设备 $target 不在可装状态（get-state=$state）。先亮屏解锁/确认 adb 目标（网络机是 IP:5555，USB 是序列号，型号名不能当 -s 参数）" 1

  # ── 装包前只读探测（2026-12-02）：先问"这台将连的服务端通不通"，再谈装包 ──────────────
  # 三条纪律，都是今天学来的：
  #   · **站在设备上打**（走 $ADB_BIN，绝不用本机 curl 冒充 —— 今天本机 /healthz 拿到 200，K90 屏幕上还挂着红横幅）；
  #   · 不可达**只打红字、不阻断装包**：装包与连通是两件事，混成一个 = 把两个病当一个治；
  #   · 红字必须逐字给三样：探测到的基址、设备侧失败原文、以及"这不是装包失败，是这台连不上服务端"。
  # 判据与探测实现都在唯一真源 mb_apk_identity.sh（`bash scripts/mb_apk_identity.sh probe <目标>` 可单独自查）。
  local bu="" purl="" psrc="" probe_out="" probe_rc=0
  bu="$(mb_device_base_url "$ADB_BIN" "$target" "$EXPECTED_PACKAGE" "$ROOT/src/app/lib/core/config.dart" 2>/dev/null)" || bu=""
  if [ -n "$bu" ]; then
    purl="${bu%%|*}"; psrc="${bu#*|}"
    log "· 装包前只读探测（设备侧实测，不用本机 curl 冒充）：$purl（来源：$psrc）"
    probe_out="$(mb_device_http_probe "$ADB_BIN" "$target" "$purl" 2>&1)"; probe_rc=$?
    printf '%s\n' "$probe_out" | sed 's/^/    /'
    if [ "$probe_rc" != 0 ]; then
      printf '⚠ 装包前的连通性探测没通过（**不影响装包，装包照做** —— 这是两件事）：\n' >&2
      printf '    ① 探测到的基址：%s（来源：%s）\n' "$purl" "$psrc" >&2
      printf '    ② 设备侧的失败原文：%s\n' "$(printf '%s' "$probe_out" | tr '\n' ' ')" >&2
      printf '    ③ **这不是装包失败，是这台连不上服务端** —— 先确认服务端在不在（%s/healthz），别去怀疑这颗包。\n' "$purl" >&2
    fi
  else
    printf '⚠ 装包前探测**未做**：读不出这台要连的基址（shared_prefs 里没有 flutter.cfg_base_url，打包默认也读不出）—— **没测**不等于通。\n' >&2
  fi

  # ── 取证先于动作（V3 的死规矩）：装之前就把设备侧原始回读**原样重定向**落盘 ──────────
  # 这份实物同时是"那条判词允许存在"的前提与 `--self-test` per-user 档的喂食源。
  # 没有它 ⇒ 那条判词与那两档都不许存在，汇报里必须明写「per-user 判档：未做（缺 dumpsys-peruser.txt 实物）」。
  local EV_DIR EV_PRE EV_POST
  EV_DIR="$(mb_evidence_dir "$MACHINE_TAG" "$want_vn")"
  EV_PRE="$EV_DIR/dumpsys-peruser.txt"
  EV_POST="$EV_DIR/dumpsys-peruser.postinstall.txt"
  mb_foreground_users "$ADB_BIN" "$target" || die "前台用户两路回读不一致或读不出 —— 不许猜一个用户号往下装" 1
  local FU="${MB_FU_PRIMARY:?}"
  mb_evidence_capture "$EV_PRE" "$ADB_BIN" "$target" "$EXPECTED_PACKAGE" "pre-install（装之前现场）" \
    || die "取证没落盘（$EV_PRE）⇒ 按 V3 的实物禁令，这一轮**不许装**（判词的存在以实物为前提）" 1

  log "· 装前设备上现在是什么（dumpsys 原文，grep versionName/versionCode/lastUpdateTime）："
  local before; before="$(device_dumpsys "$target" || true)"
  local blines; blines="$(device_grep "$before" 'versionName=|versionCode=|lastUpdateTime=')"
  local bperuser; bperuser="$(device_grep_peruser "$before")"
  if [ -z "$blines" ]; then
    printf '    （dumpsys package %s 里没有 versionName —— 这台没装过本包）\n' "$EXPECTED_PACKAGE" >&2
    if [ "${MB_ALLOW_FRESH_INSTALL:-0}" = "1" ]; then
      log "  ⚠ MB_ALLOW_FRESH_INSTALL=1：继续走**全新安装**。MIUI 上全新安装是那条"连对话框都不出"的危险路，"
      log "    装失败**不许**再 uninstall/pm clear（那会把本地数据一并带走），停下来交给人处理。"
    else
      printf '✗ 设备上查不到 %s 的安装记录 —— 判**不可装**并退出非零。\n' "$EXPECTED_PACKAGE" >&2
      printf '  查不到就没法做"装前 vs 装后"对账，而全新安装在这台 MIUI 上是把 app 弄没的那条路（今天下午就这么丢过一台）。\n' >&2
      printf '  要确实装全新机：显式加 MB_ALLOW_FRESH_INSTALL=1，并且先跟设备的主人打招呼。\n' >&2
      printf '  （另一种可能更常见：包**还在**、只是前台用户 installed=false —— 那是 per-user 的事，看上面那份取证与下面的 V3 判定，别去 uninstall。）\n' >&2
      return 1
    fi
  else
    printf '%s\n' "$blines" | sed 's/^/    /'
  fi
  # 装前就把 per-user 那一坨原样打出来（以前这里**什么都不打**，所以前台用户没装也看不见）
  log "· 装前 per-user 原文（以前回读根本不看这一坨 —— 现在原样打，交给唯一那份解析）："
  if [ -n "$bperuser" ]; then printf '%s\n' "$bperuser" | sed 's/^/    /'
  else printf '    （dumpsys 里没有任何 `User N:` 块 —— 这台确实一颗都没装过）\n'; fi

  local cur_vn cur_vc cur_lu
  cur_vn="$(printf '%s\n' "$blines" | sed -n 's/.*versionName=\([^ ]*\).*/\1/p' | head -1)"
  cur_vc="$(printf '%s\n' "$blines" | sed -n 's/.*versionCode=\([0-9]*\).*/\1/p' | head -1)"
  cur_lu="$(printf '%s\n' "$blines" | grep -m1 'lastUpdateTime=' | tr -d '[:space:]')"
  if [ "$cur_vn" = "$want_vn" ]; then
    printf '✗ 设备上已经装着本轮的 versionName=%s —— 这一轮没有新东西可装；同版本 -r 会被 PackageManager 静默跳过而 adb 照样回 Success（就是今天中午那个坑）。\n' "$cur_vn" >&2
    printf '  重新构建拿一个新身份再装（本脚本每轮身份都不同）。\n' >&2
    printf '  例外：如果设备上那颗**身份对但前台用户没装上**（V3 判红那种），正解是处置 per-user，不是重编 ——\n' >&2
    printf '        %s\n' "adb -s $target shell pm install-existing --user $FU $EXPECTED_PACKAGE" >&2
    reinstall_guide >&2
    return 1
  fi
  if [ -n "$cur_vc" ] && [ -n "$want_vc" ] && [ "$cur_vc" -gt "$want_vc" ] 2>/dev/null; then
    printf '✗ 设备上装着 versionCode=%s，比本轮 %s 还新 —— 这是降级安装，先查是谁装的，别急着卸载。\n' "$cur_vc" "$want_vc" >&2
    reinstall_guide >&2
    return 1
  fi
  log "· 安装：$ADB_BIN -s $target install -r '$APK'"
  local out; out="$("$ADB_BIN" -s "$target" install -r "$APK" 2>&1)"; local rc=$?
  printf '%s\n' "$out" | sed 's/^/    /'
  # ── adb 回 Success **不算装成功**：一律以设备侧回读为准（下面是**五件套**，不是三件套）──
  log "· 装后回读五件套：① versionName 逐字 ② versionCode ③ lastUpdateTime 变大 ④ pm path→pull→sha256/cmp 逐字 ⑤ 前台用户可用性（V3）"
  local after; after="$(device_dumpsys "$target" || true)"
  mb_evidence_capture "$EV_POST" "$ADB_BIN" "$target" "$EXPECTED_PACKAGE" "post-install（装完之后）" || true
  local alines; alines="$(device_grep "$after" 'versionName=|versionCode=|lastUpdateTime=')"
  printf '%s\n' "${alines:-    （回读为空 —— 包没落地）}" | sed 's/^/    /'
  local new_vn new_vc new_lu
  new_vn="$(printf '%s\n' "$alines" | sed -n 's/.*versionName=\([^ ]*\).*/\1/p' | head -1)"
  new_vc="$(printf '%s\n' "$alines" | sed -n 's/.*versionCode=\([0-9]*\).*/\1/p' | head -1)"
  new_lu="$(printf '%s\n' "$alines" | grep -m1 'lastUpdateTime=' | tr -d '[:space:]')"
  local fail=0
  # ① / ② 身份与号：本轮身份的**设备侧真值**，不是 sidecar 说什么
  [ "$new_vn" = "$want_vn" ] || { printf '✗ 装后 versionName=%s，本轮要的是 %s —— adb 回的是 Success，但设备上不是这颗包\n' "${new_vn:-空}" "$want_vn" >&2; fail=1; }
  [ "$new_vc" = "$want_vc" ] || { printf '✗ 装后 versionCode=%s，本轮要的是 %s\n' "${new_vc:-空}" "$want_vc" >&2; fail=1; }
  # ③ lastUpdateTime：同版本被跳过的形状
  if [ "$new_vn" = "$want_vn" ] && [ "$new_lu" = "$cur_lu" ] && [ -n "$cur_lu" ]; then
    printf '✗ versionName 对上了但 lastUpdateTime 纹丝不动（%s）—— PackageManager 把这次 -r 跳过了，等于没装\n' "$cur_lu" >&2; fail=1
  fi
  # ④ pm path → pull → sha256sum / cmp：设备上那**几十字节**就是我刚验过的那一颗
  local pmpath="" codepath="" pullfile="" cmpverdict="未做"
  pmpath="$("$ADB_BIN" -s "$target" shell pm path "$EXPECTED_PACKAGE" 2>&1 | tr -d '\r' | sed -n 's/^package://p' | head -1)"
  if [ -z "$pmpath" ]; then
    # 这是 V3 的形状之一：前台用户没有代码路径，但包体在盘上（dumpsys 的 codePath 还在）
    codepath="$(printf '%s\n' "$after" | sed -n 's/^[[:space:]]*codePath=//p' | head -1 | tr -d '\r')"
    printf '! 第④件：pm path 回**空** —— 前台用户 User %s 没有这份代码路径（V3 的形状）；退而用 dumpsys 的 codePath 取证：%s\n' "$FU" "${codepath:-（连 codePath 都没有）}" >&2
    pmpath="$codepath"
  fi
  if [ -n "$pmpath" ]; then
    local tmpdir; tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/mb-pull-XXXXXX")"
    pullfile="$tmpdir/$(basename "$pmpath")"
    if "$ADB_BIN" -s "$target" pull "$pmpath" "$pullfile" >/dev/null 2>&1 && [ -s "$pullfile" ]; then
      local want_sha got_sha
      want_sha="$(mb_sha256 "$APK")"; got_sha="$(mb_sha256 "$pullfile")"
      printf '    设备侧路径 : %s\n' "$pmpath"
      printf '    pull 落地  : %s（%s 字节）\n' "$pullfile" "$(stat -c %s "$pullfile" 2>/dev/null || echo '?')"
      printf '    sha256 期望: %s\n' "${want_sha:-读不出}"
      printf '    sha256 实测: %s\n' "${got_sha:-读不出}"
      if [ -n "$want_sha" ] && [ "$want_sha" = "$got_sha" ] && cmp -s "$APK" "$pullfile"; then
        cmpverdict="逐字相等（sha256 同值 + cmp 无差异）"
        log "    ✓ 第④件过了：设备上那颗与权威产物**逐字相等**（pull 回来的字节 == 我验过的字节）"
      else
        cmp -l "$APK" "$pullfile" 2>/dev/null | head -5 | sed 's/^/      cmp 差异: /' >&2
        printf '✗ 第④件不过：设备上那颗与权威产物不是同一份字节（sha %s vs %s）—— 装上去的不是我刚验的那颗\n' "${want_sha:0:12}…" "${got_sha:0:12}…" >&2
        fail=1
      fi
    else
      printf '✗ 第④件不过：adb pull 拉不回设备侧那份 apk（%s）—— 拿不到字节就没法逐字对，判红不判绿\n' "$pmpath" >&2
      fail=1
    fi
  else
    printf '✗ 第④件不过：pm path 与 codePath 都给不出路径 —— 设备侧根本没有这份 apk，判红\n' >&2
    fail=1
  fi
  # ⑤ 前台用户可用性（V3 的合取项）。**装成功 = (身份==本轮) ∧ (前台 user installed=true ∧ notLaunched=false)**
  local peruser_ok=0
  if [ -f "$EV_POST" ]; then
    mb_peruser_judge "$EV_POST" "$FU" "$target" "$EXPECTED_PACKAGE" "$MACHINE_TAG" && peruser_ok=1
  else
    printf '✗ V3 判红：装后实物没落盘（%s）—— 没有实物的判定一律算"没查"，按红处置，不许静默绿\n' "$EV_POST" >&2
  fi
  # notLaunched=true 是"从没在这个用户起跑过"：这一轮我们自己起一次（只碰本条线这颗），再回读一次
  if [ "$peruser_ok" = 0 ] && [ "${MB_PERUSER_INSTALLED:-}" = "true" ] && [ "${MB_PERUSER_NOT_LAUNCHED:-}" = "true" ] \
     && [ "${MB_NO_LAUNCH:-0}" != "1" ]; then
    log "· 前台用户已 installed=true 但 notLaunched=true —— 本脚本自己起一次 Activity（只碰 $EXPECTED_PACKAGE，不碰别人的包），再回读一次"
    if device_launch "$target"; then
      sleep 3
      log "  · 焦点回读：$(device_focus "$target")"
      after="$(device_dumpsys "$target" || true)"
      mb_evidence_capture "$EV_POST" "$ADB_BIN" "$target" "$EXPECTED_PACKAGE" "post-launch（起过一次之后）" || true
      if mb_peruser_judge "$EV_POST" "$FU" "$target" "$EXPECTED_PACKAGE" "$MACHINE_TAG"; then peruser_ok=1; fi
    else
      printf '! 起 Activity 没成功（monkey 没回 Events injected: 1）—— "真跑得起来"这一项就是没过，不给自己找台阶\n' >&2
    fi
  fi
  [ "$peruser_ok" = 1 ] || { printf '✗ 第⑤件（前台用户可用性）不过 ⇒ 整轮判红：合取式里少一项就不是"装成功"\n' >&2; fail=1; }
  # 屏上对账的提示（屏上那格念的必须与这里逐字相等 —— 那是 V2 的产物自证，取证归设备那条线）
  log "· 屏上对账：「我的」页最底部那一格应逐字念 $want_vn $EXPECTED_PACKAGE（长按可复制）。**没拍到的话不许写"屏幕上对"。**"
  if [ "$fail" = 0 ]; then
    log "✓ 装成功（合取式全绿）：身份 $new_vn / versionCode=$new_vc / ${new_lu:-lastUpdateTime 未知} / 设备侧字节$cmpverdict / 前台 User $FU installed=true ∧ notLaunched=false"
    log "  取证两帧：$EV_PRE ／ $EV_POST"
    return 0
  fi
  printf '✗ 判定 FAIL：adb 的输出（上面那几行）不算数，按下面这条安全路走，别自己去 uninstall：\n' >&2
  printf '  若是 per-user 那一项红，处置命令在上面（本脚本**只打印不执行**，状态归人改）。\n' >&2
  reinstall_guide >&2
  return 1
}
# ─────────────────────────────────────────────────────────────────────────────
# 模式二/三：sweep（只移不建）与 build（唯一正路）
# ─────────────────────────────────────────────────────────────────────────────
# ── V4 的"脏的是谁"分辨：**判据在唯一真源里（scripts/mb_apk_identity.sh 的 mb_v4_artifact_is_clean）**──
# 这里只留两个入口共用的调用壳与日志。为什么不在这里再写一份判据：今天一个身份形状抄了三份就漏过一回
# （ID_RE_CANON / ID_RE / gradle v1），判据抄两份同理 —— node 自测喂的是 bash 那份，写在这儿就测不到。
# 三条机器查全等（身份逐字 == 当前 HEAD 该有的干净身份 ∧ sidecar 指纹 == 本轮现算 ∧ 任一不成立即不豁免）
# 全在 mb_v4_artifact_is_clean 里，`bash scripts/mb_apk_identity.sh v4-exempt <apk> <身份> <指纹>` 可单独自查。
v4_artifact_is_clean_under_dirty_tree() {  # <期望的干净身份> <本轮构建输入指纹> → 0=豁免
  mb_v4_artifact_is_clean "$APK" "$1" "$2"
}
v4_log_clean_exempt() {  # <未提交改动数> <身份> <指纹>
  log "· V4 说明（不是逃生口，也**不打【申报】**）：工作区有 $1 个未提交改动，但**没有一个进这颗包** ——"
  log "    要装的权威产物身份 $2（干净，且就是当前 HEAD 该有的那颗），它的 buildInputFingerprint 与本轮现算逐字相等（${3:0:16}…）"
  log "    ⇒ 脏的是构建输入之外的文件（脚本/文档）。真把 src/app/{lib,assets,android} / pubspec / 能力清单改脏，"
  log "      上面那两条就当场对不上，V4 立刻恢复拒装。"
  log "    自查：bash scripts/mb_apk_identity.sh v4-exempt '$APK' '$2' '$3'"
}

if [ "$MODE" = check ]; then
  run_check "$CHECK_APK"; exit $?
fi
if [ "$MODE" = verify ]; then
  # --verify / --verify --install 只认权威那颗：$APK 是 line-scoped 的，共用 scratch 上那颗从来不在候选里
  run_check "$APK" || exit 1
  [ -n "$INSTALL_TARGET" ] || { log "· --verify 只核验不装（要装就加 --install <adb目标>）；核验的是权威产物 $APK"; exit 0; }
  # ── V4 在**唯一合法的装包入口**上咬这一口（`--verify --install` 才是装包那条路，闸门必须在这儿）──────
  # 两条判据任一命中就拒：① 包体实况（aapt 读出来的那串）/ sidecar 说的身份里带 -dirty；② 当下工作区不干净。
  # 实况优先：aapt 的 versionName 是烤进包体的那串，sidecar 只是它的影子。
  V_SC_VN="$(mb_sidecar_get "$(mb_sidecar_path "$APK")" versionName 2>/dev/null || true)"
  V_TREE_DIRTY="$(mb_git_dirty_count "$ROOT")" || V_TREE_DIRTY=""
  V_GIT_SHORT="$(mb_git_short "$ROOT" 2>/dev/null || true)"
  V_FP_NOW="$(mb_build_input_fingerprint_hex 2>/dev/null || true)"
  if [ "${V_TREE_DIRTY:-1}" != "0" ] && v4_artifact_is_clean_under_dirty_tree "${V_GIT_SHORT}·${LINE_ID}" "${V_FP_NOW:-}"; then
    v4_log_clean_exempt "${V_TREE_DIRTY}" "${V_GIT_SHORT}·${LINE_ID}" "${V_FP_NOW}"
  else
    mb_assert_install_allowed "${MB_OWN_VERSION_NAME:-$V_SC_VN}" "${V_TREE_DIRTY:-1}" \
      || die "V4 拦下了：这一颗是脏包（身份带 -dirty 或工作区未提交），默认不许上设备 —— 确实要装就显式 MB_ALLOW_DIRTY=1，并在交活汇报里申报" 2
  fi
  [ "${MB_DIRTY_DECLARED:-0}" = "1" ] && log "· 【申报】本轮走的是 V4 逃生口 MB_ALLOW_DIRTY=1：装的是脏包，屏幕上那一格会照实念 -dirty（不许抹掉）"
  # 装之前**再核一次** sha256：今天下午就是"校验通过 → 另一条线在两次拷贝之间重编 → 把我们骗去装了别人的包"
  run_check "$APK" || die "临装前复验不过：权威产物在校验之后被动过，这轮不装" 1
  verify_install "$INSTALL_TARGET" "$(mb_sidecar_get "$(mb_sidecar_path "$APK")" versionName)" "$(mb_sidecar_get "$(mb_sidecar_path "$APK")" versionCode)" || exit 1
  exit 0
fi
if [ "$MODE" = sweep ]; then
  mb_lock "$LOCK_SCRATCH" || die "拿不到 scratch（共用落地区）的锁，本轮不动它" 1
  mb_lock "$LOCK_LINE"    || die "拿不到权威目录的锁，本轮不动它" 1
  trap 'mb_unlock || true' EXIT
  sweep_outputs "manual-sweep"; exit 0
fi

# ── 工作区状态 + 本轮身份（V1 内容派生 / V4 脏就拒装）─────────────────────────────
# **先算身份再进临界区**：V4 的拒装必须发生在"开编之前"，不能编完 20 分钟才说不让装。
GIT_SHORT="$(mb_git_short "$ROOT")"
GIT_HEAD="$(cd "$ROOT" && timeout 10 git rev-parse HEAD 2>/dev/null | tr -d '[:space:]')" || GIT_HEAD=""
GIT_DIRTY="$(mb_git_dirty_count "$ROOT")" || GIT_DIRTY=""
if [ -z "$GIT_DIRTY" ]; then
  GIT_DIRTY=""; log "⚠ 读不到 git 工作区状态（没 git / 超时 / 不是仓库）—— V4 一侧按**脏**处理：这是保守侧，宁可拒装也不放脏包上机"
fi
GIT_DIRTY_FLAG=0; [ -n "${GIT_DIRTY:-}" ] && [ "$GIT_DIRTY" != "0" ] && GIT_DIRTY_FLAG=1
export MB_PROJECT_ROOT="$ROOT" MB_FLUTTER_ARGS_FOR_FINGERPRINT="${FLUTTER_ARGS[*]:-}"
FP_NOW="$(mb_build_input_fingerprint_hex)" || die "算不出构建输入指纹 —— 没有指纹就没有「输入未变」这件事，本轮不许复用旧产物，也不许硬编" 1
# 指纹是身份的**组成**（V1 补，lead 2026-12-02 拍板）：dirty 构建的身份后缀 `-dirty+<前 6 位>` 从这儿来。
# 必须在这里 export：派生身份（锁外那次与锁内那次）、复用判定、台账对账三处都要读到**同一份**指纹，
# 任何一处漏了都会被 mb_identity_of 当场判红（脏构建没指纹 = 不许发身份），不会悄悄降级成旧形状。
export MB_FP_FOR_IDENTITY="$FP_NOW"
mb_derive_identity "$LEDGER" "$GIT_SHORT" "$GIT_DIRTY_FLAG" "$LINE_ID" ${FORCE_REVISION:+--force-revision} ${FORCE_REVISION:+"$FORCE_REVISION"} "$SHARED_LEDGER" \
  || die "派生本轮构建身份失败（见上面红字）" 1
export MB_BUILD_ID MB_APP_ID_SUFFIX="$SUFFIX" MB_APP_ID="$EXPECTED_PACKAGE"
BUILD_STARTED="$(date '+%Y-%m-%dT%H:%M:%S%z')"
BUILD_START_EPOCH="$(date +%s)"

log "· 本轮身份（**内容的函数，不是构建的副产品**）："
log "    versionName = $MB_VERSION_NAME        ← <git 短哈希>$([ "$GIT_DIRTY_FLAG" = 1 ] && echo ' + (-dirty)')·<lineId>，**里面没有时钟**"
log "    versionCode = $MB_VERSION_CODE        ← 号的来源：$MB_ID_SOURCE（台账历史最大号 $MB_ID_BASELINE，上界 $MB_VERSION_CODE_MAX）"
case "$MB_ID_SOURCE" in
  reuse)  log "    台账里已经有「$MB_VERSION_NAME」这个身份 ⇒ **复用它的号 $MB_VERSION_CODE**，不 mint（这就是「一个 commit 只该有一个号」）" ;;
  mint)   log "    台账里没有这个身份 ⇒ 取历史最大值 + 1 = $MB_VERSION_CODE（严格大于每一个历史号，倒退就判红）" ;;
  forced) log "    ⚠ --force-revision：同一身份再抬一号（原因：$MB_ID_REASON）—— 原因会写进台账，谁抬的、为什么，事后查得到" ;;
esac
log "    构建输入指纹 = ${FP_NOW:0:16}…（Dart 全量 + 资源 + 原生侧 + 编译期注入 + 能力清单，只看内容不看 mtime）"
log "    gitHead=${GIT_HEAD:-unknown}｜未提交改动 ${GIT_DIRTY:-未知} 个$([ "$GIT_DIRTY_FLAG" = 1 ] && echo '（身份里带 -dirty）')"

# ── V4：dirty 就是脏 —— 默认拒绝 --install（要 MB_ALLOW_DIRTY=1 并申报）───────────────
if [ -n "$INSTALL_TARGET" ]; then
  # 但要分清"脏的是谁"。2026-12-02 实测：包是 22:1x 从**干净树**编出来的（身份 `4f350d2·agent`、不带 -dirty），
  # 我随后只改了 `scripts/agent_build.sh` 一个脚本文件，树变脏 ⇒ V4 把**这颗没变过的包**也拦在机外，
  # 而它拦的理由（"这轮是脏包"）对这颗包并不成立 —— 拿 MB_ALLOW_DIRTY=1 硬过又会打出一条假的【申报】。
  # 于是把判据钉在**要装的那颗包**上，三条机器查全等才放行（这是收窄，不是松口）：
  #   ① 权威产物的身份**不带 -dirty**，且逐字等于"当前 HEAD 该有的干净身份" `<gitShort>·<lineId>`（HEAD 一动就作废）；
  #   ② 它的 sidecar.buildInputFingerprint 与本轮现算的 FP_NOW **逐字相等** ⇒ 脏掉的那些文件一个都没进包；
  #   ③ 上面任何一条不成立（改了 lib/assets/android、pubspec、analysis_options、dart-defines、能力清单）⇒ 照旧 V4 拒装。
  if [ "${GIT_DIRTY:-1}" != "0" ] && v4_artifact_is_clean_under_dirty_tree "${GIT_SHORT}·${LINE_ID}" "${FP_NOW:-}"; then
    v4_log_clean_exempt "${GIT_DIRTY}" "${GIT_SHORT}·${LINE_ID}" "${FP_NOW}"
  else
    mb_assert_install_allowed "$MB_VERSION_NAME" "${GIT_DIRTY:-1}" \
      || die "V4 拦下了：这一轮是脏包，默认不许往设备上装（正路是把改动收进 HEAD；确实要装就 MB_ALLOW_DIRTY=1 并在汇报里申报）" 2
  fi
else
  [ "$GIT_DIRTY_FLAG" = 1 ] && log "· 本轮工作区是脏的（${GIT_DIRTY} 个改动）⇒ 身份带 -dirty。没带 --install，所以只是构建；真要装那一步会被 V4 拦。"
fi

# ── 进临界区：两把锁，顺序固定（先 scratch 后 line，两处同序就不会互锁死）────────────
# 撞锁**只让路不杀人**：本脚本从不 kill 任何进程（要杀也只按 pid 文件 + kill -0 确认，见 CONTRACTS.md）。
mb_lock "$LOCK_SCRATCH" || die "拿不到 scratch（共用落地区）的锁，本轮不编（本脚本不会去杀持锁的那个进程，只让路）" 1
mb_lock "$LOCK_LINE"    || die "拿不到权威目录的锁，本轮不编（同上，只让路）" 1
# EXIT 时**一定**解锁（早退也不能把锁留在盘上让别人干等）；僵尸产物由 cleanup_on_failure 负责移开（不删）。
trap 'rc=$?; cleanup_on_failure "$rc"; mb_unlock || true' EXIT
ON_TRAP=1

mkdir -p "$(dirname "$APK")" || die "建不出权威目录：$(dirname "$APK")" 1

# ── 账本衔接：换到 line-scoped 目录不等于换掉历史（否则 versionCode 会退回旧号重演今天的坑）──
if [ ! -f "$LEDGER" ] && [ -f "$SHARED_LEDGER" ]; then
  log "· 权威 ledger 不存在，从共用 scratch 上的历史账本**复制**一份做正账（原文件一字不动，只读参考）："
  log "    $SHARED_LEDGER  →  $LEDGER"
  cp -p -- "$SHARED_LEDGER" "$LEDGER" || die "复制历史账本失败：$SHARED_LEDGER → $LEDGER" 1
fi

# ── 输入未变 ⇒ 复用已有权威产物（**不重编、不 mint**）：止住"一个 commit 三个版本号"的那一刀 ──
# 复用的条件必须**同时**成立，缺一条就重编（宁可多编一次，也不许把"看着像"的旧包端出去）：
#   ① 权威产物在，且归属判定 = ours（包体实况 == sidecar == ledger，且带 capability 块）；
#   ② 它 sidecar 里的身份**逐字等于**本轮派生出来的身份（vn 与 vc 都要对 —— 旧时代那种带时间戳的身份
#      在这里就地对不上，于是必然重编，这正是"统一版本"要的效果）；
#   ③ 它的 sidecar.buildInputFingerprint 逐字等于本轮现算的指纹（内容级，不看 mtime）；
#   ④ 没有位置漂移（躺在它自己自证的权威位置上）。
# `--force-revision <原因>` 是无条件重编 + 抬一号（原因进台账），留给"我就是知道要再出一版"的场合。
REUSE_VERDICT=0
if [ -n "$FORCE_REVISION" ]; then
  log "· --force-revision（原因：$FORCE_REVISION）⇒ 无条件重编并抬一号；这一轮不走复用。"
elif [ -f "$APK" ]; then
  REUSE_VERDICT=1
  mb_classify "$APK" "$EXPECTED_PACKAGE" "$LEDGER" "$SHARED_LEDGER" || REUSE_VERDICT=0
  if [ "$REUSE_VERDICT" = 1 ] && [ -n "${MB_OWN_PATH_DRIFT:-}" ]; then
    log "· 位置漂移 ⇒ 不复用：${MB_OWN_PATH_DRIFT}"
    REUSE_VERDICT=0
  fi
  if [ "$REUSE_VERDICT" = 1 ]; then
    sc_vn="$(mb_sidecar_get "$(mb_sidecar_path "$APK")" versionName || true)"
    sc_vc="$(mb_sidecar_get "$(mb_sidecar_path "$APK")" versionCode || true)"
    sc_fp="$(mb_sidecar_get "$(mb_sidecar_path "$APK")" buildInputFingerprint || true)"
    [ "$sc_vn" = "$MB_VERSION_NAME" ] || { log "· 权威产物身份是 ${sc_vn:-空}，本轮派生的是 $MB_VERSION_NAME ⇒ 不是同一颗，重编。"; REUSE_VERDICT=0; }
    [ "$sc_vc" = "$MB_VERSION_CODE" ] || { log "· 权威产物 versionCode 是 ${sc_vc:-空}，本轮台账给的号是 $MB_VERSION_CODE ⇒ 号与产物不同源，重编。"; REUSE_VERDICT=0; }
    if [ "${sc_fp:-}" != "$FP_NOW" ]; then
      log "· 构建输入变了（或这颗没有指纹块）⇒ 重编："
      log "    现场 sidecar.buildInputFingerprint = ${sc_fp:-（没有这一项：V1 之前的产物）}"
      log "    本轮现算                      = $FP_NOW"
      REUSE_VERDICT=0
    fi
  fi
else
  log "· 权威目录里没有产物（$APK）⇒ 本轮必须构建"
fi

if [ "$REUSE_VERDICT" = 1 ]; then
  log ""
  log "✓ 无需重编：输入未变，复用 $MB_VERSION_NAME（versionCode=$MB_VERSION_CODE，与台账一字不差）"
  log "  依据：构建输入指纹逐字相等（$FP_NOW），且这颗权威产物的包体实况 == sidecar == ledger、capability 块在、位置没漂。"
  log "  这一轮**没有 mint 新号、没有重编、没有 mv**：ledger 一行都不写，quarantine 一件都不进。"
  log "  确实要再出一版（同身份第 2 版）：bash scripts/agent_build.sh --force-revision \"<为什么>\""
  # 复用 ≠ 免检：照样跑一遍完整核验（sha / sidecar / ledger / capability / 位置），不过就不上岗
  run_check "$APK" || die "复用前一秒的完整核验没过 —— 这一颗不能上岗，重编或按红字处置" 1
  ON_TRAP=0
  mb_unlock || true
  log ""
  log "✓ 本轮完成（**复用，未重编**）。权威产物：$APK"
  log "  versionName  $MB_VERSION_NAME"
  log "  versionCode  $MB_VERSION_CODE（来源：复用台账）"
  log "  sha256       ${MB_OWN_SHA:-?}"
  log "  输入指纹      ${FP_NOW:0:16}…（与 sidecar 里那份逐字相等）"
  log "  屏幕对账：「我的」页最底部那行应显示 $MB_VERSION_NAME $EXPECTED_PACKAGE，长按可复制"
  if [ -n "$INSTALL_TARGET" ]; then
    log ""
    log "· 装之前**再核一次** sha256（今天下午那次就死在「校验通过 → 两次拷贝之间被重编 → 装了别人的」）："
    run_check "$APK" || die "临装前复验不过：权威产物在校验之后被动过，这轮不装" 1
    verify_install "$INSTALL_TARGET" "$MB_VERSION_NAME" "$MB_VERSION_CODE" || exit 1
  fi
  exit 0
fi

# ── 真要构建才走到这里：先把两个区域的现场产物移开留证（**永不 rm**），再登记本轮的号 ──
sweep_outputs "pre-build"

# 号在锁内**重新派生一次**（锁外那次只给 V4 闸门与复用判定用；并发时以锁内这次为准）
mb_derive_identity "$LEDGER" "$GIT_SHORT" "$GIT_DIRTY_FLAG" "$LINE_ID" ${FORCE_REVISION:+--force-revision} ${FORCE_REVISION:+"$FORCE_REVISION"} "$SHARED_LEDGER" \
  || die "锁内派生身份失败" 1
export MB_BUILD_ID MB_VERSION_CODE
if [ "${MB_NO_MONOTONIC_CODE:-0}" = "1" ]; then
  log "⚠ MB_NO_MONOTONIC_CODE=1：本轮不动 versionCode（沿用 pubspec 的 flutter.versionCode）—— 同版本 -r 会被静默跳过，只在特殊对账时用"
  unset MB_VERSION_CODE
else
  # 登记"预留"：编失败也认账（号不许回收，回收就是重演"同版本被跳过"）。原因与指纹一起落账，事后查得到。
  mb_ledger_record "$LEDGER" "$MB_VERSION_CODE" "$MB_VERSION_NAME" "$GIT_SHORT" "$EXPECTED_PACKAGE" "planned" "${MB_ID_REASON:-}" "$FP_NOW"
fi

# ── 构建 ─────────────────────────────────────────────────────────────────────
log "· 构建：MB_APP_ID_SUFFIX=$SUFFIX → $EXPECTED_PACKAGE（身份经 MB_BUILD_ID/MB_VERSION_CODE 注入 gradle）"
BUILD_ARGS=()
[ -n "${MB_BASE_URL:-}" ] && BUILD_ARGS+=("--dart-define=MUSICBOX_BASE_URL=$MB_BASE_URL")
# 屏幕那一格的兜底：原生通道取不到时读编译期 define（lib/features/me/build_number.dart 的退路），
# 值与清单里的 versionName 同源，所以"屏幕所见 == 清单真值"不会因为退路而分叉。
BUILD_ARGS+=("--dart-define=MB_BUILD_ID=$MB_BUILD_ID" "--dart-define=MB_APP_ID=$EXPECTED_PACKAGE")
( cd "$APP_DIR" && "$FLUTTER" build apk --debug "${BUILD_ARGS[@]}" ${FLUTTER_ARGS[@]+"${FLUTTER_ARGS[@]}"} )

# ── 硬校验①（在 scratch 上验"这确实是本轮编出来的那颗"，验的是 gradle 刚写的字节）──────
[ -f "$SCRATCH_APK" ] || die "构建没有产出 APK（$SCRATCH_APK）—— 不许去抓共用路径上任何"看起来是产物"的旧包，本轮没有产物" 1
NEW_MTIME="$(mb_mtime "$SCRATCH_APK")"
[ "$NEW_MTIME" -ge "$BUILD_START_EPOCH" ] || die "scratch 产物 mtime($(date -d "@$NEW_MTIME" '+%F %T')) 早于本次构建开始($(date -d "@$BUILD_START_EPOCH" '+%F %T'))，是陈旧包" 1
NEW_SHA="$(mb_sha256 "$SCRATCH_APK")"
[ -n "$NEW_SHA" ] || die "算不出产物 sha256" 1
NEW_SIZE="$(stat -c %s "$SCRATCH_APK" 2>/dev/null || echo 0)"
# 与本轮之前移开的任何一颗同 sha ⇒ **只有在那一颗的身份不是本轮身份时**才算僵尸。
# 这条在 V1 之前是无条件红的（那时身份里带分钟，同 sha 只可能是"根本没重新出包"）。现在身份里没有时钟：
# 同一身份 + 同一内容的重编**逐字一样才是对的** —— 拿同 sha 当"没干活"的证据，会把自己的确定性判成事故
# （2026-12-02 实测踩过：指纹误把 CMake 的 .cxx 算进去 ⇒ 复用判否 ⇒ 重编出一颗与上一轮逐字相同的包 ⇒ 被判僵尸，
#   而那时包体身份、sha、sidecar、ledger 全都是对的，四条判据里三条绿的 —— 假红比假绿更让人不敢信这套东西）。
# 僵尸仍然由三条抓死，一条没松：① 构建前 scratch/权威都被 sweep 腾空（上面）② mtime ≥ 本次构建开始（上面那条 die）
# ③ 包体实况的 package/versionName/versionCode == 本轮身份（下面 aapt 那三条）。
for QD in "$QUARANTINE" "$LINE_QUARANTINE"; do
  [ -d "$QD" ] || continue
  while IFS= read -r q; do
    [ -f "$q" ] || continue
    if [ "$(mb_sha256 "$q")" = "$NEW_SHA" ]; then
      qid="$(mb_sidecar_get "${q}.manifest.json" versionName 2>/dev/null || true)"
      [ -n "$qid" ] || qid="$(mb_sidecar_get "${q%.apk}.manifest.json" versionName 2>/dev/null || true)"
      if [ -z "$qid" ] && mb_badging "$q" 2>/dev/null; then qid="${MB_BADGE_VERSION_NAME:-}"; fi
      if [ "$qid" = "$MB_BUILD_ID" ]; then
        log "· 与 $QD 里的 $(basename "$q") 逐字相同 —— 但**它的身份就是本轮身份**（$qid）⇒ 这是确定性重编，不是僵尸（僵尸看 mtime 与身份那三条）"
        continue
      fi
      die "产物与 $QD 里的 $(basename "$q") sha256 完全相同（$NEW_SHA），而那颗的身份是「${qid:-读不出}」≠ 本轮「$MB_BUILD_ID」—— 换了身份却一个字节都没变 = gradle 没真出包（或没吃到注入），别装" 1
    fi
  done < <(find "$QD" -maxdepth 1 -type f -name '*.apk' 2>/dev/null)
done

mb_badging "$SCRATCH_APK" || die "aapt 读不出本轮产物的清单 —— 无自证的包不许上岗" 1
[ "$MB_BADGE_PACKAGE" = "$EXPECTED_PACKAGE" ] || die "包名不符：清单里是 $MB_BADGE_PACKAGE，期望 $EXPECTED_PACKAGE —— 不许装（也别装别人那颗）" 1
[ "$MB_BADGE_VERSION_NAME" = "$MB_BUILD_ID" ] || die "versionName 不符：scratch 上是 $MB_BADGE_VERSION_NAME，本轮预留的是 $MB_BUILD_ID —— gradle 没吃到注入（或吃了缓存），这轮的号不可信" 1
if [ -n "${MB_VERSION_CODE:-}" ]; then
  [ "$MB_BADGE_VERSION_CODE" = "$MB_VERSION_CODE" ] || die "versionCode 不符：清单里是 $MB_BADGE_VERSION_CODE，本轮预留的是 $MB_VERSION_CODE" 1
fi
LAST_LEDGER="$(mb_ledger_last_minute "$LEDGER")"
if [ "${MB_VERSION_CODE:-0}" -gt "${LAST_LEDGER:-0}" ] 2>/dev/null; then
  die "versionCode=$MB_VERSION_CODE 没落进 ledger（$LEDGER 里最大只有 $LAST_LEDGER）—— 没登记的号不许上岗，单调性无从证明" 1
fi
# 号与串必须**一起**登记过（planned 那一行就是干这个的）。
# ⚠️ 这里从前是 `grep -qE "^${M}\|${VN//./\\.}\|"` —— 只转义了点号。V1 补之后身份里合法地出现 `+`
#    （`3c47133-dirty+57831f·agent`），`+` 在 ERE 里是量词，那一行当场匹配不上，**新身份被自己的查账判红**
#    （2026-12-02 实测：构建成功、包也真编出来了，却在这里 die 并把产物移进 quarantine）。
#    查账不该拿正则去啃一个自己定的结构化串：改成按 `|` 切字段做**逐字相等**，从此身份里出现任何元字符都不会再骗过它。
if [ -n "${MB_VERSION_CODE:-}" ] && ! awk -F'|' -v m="$MB_VERSION_CODE" -v vn="$MB_BUILD_ID" \
     '$1 == m && $2 == vn { found = 1 } END { exit found ? 0 : 1 }' "$LEDGER" 2>/dev/null; then
  die "ledger 里找不到「$MB_VERSION_CODE|$MB_BUILD_ID」这一行 —— 号与串没有一起登记，本轮不可信" 1
fi

# ── 原子搬家：scratch → 权威目录（**我们这条线的产物永远离开共用路径**）────────────────
# 同目录 ⇒ 同一个文件系统 ⇒ `mv` 就是 rename，原子：别人要么看见旧的没有，要么看见完整的新的，
# 不会看见"搬了一半"。今天那次"同一颗在两次拷贝之间被另一条线重编"靠的是**先 sha 后 mv、mv 后再复核**：
# 搬进权威目录的字节必须逐字节等于我刚验过的那颗，否则整轮判失败（非零 ⇒ cleanup 把它 mv 进 quarantine）。
if [ -e "$APK" ] || [ -e "$(mb_sidecar_path "$APK")" ]; then
  log "· 构建期间权威目录里出现了东西（上一轮的僵尸，或别人手放的）—— 先按异物 mv 进 $LINE_QUARANTINE 留证，**不覆盖、不删**"
  mb_classify "$APK" "$EXPECTED_PACKAGE" "$LEDGER" "$SHARED_LEDGER" || true
  mb_quarantine "$APK" "$LINE_QUARANTINE" "pre-move-displaced-${MB_OWN_VERDICT:-unknown}" \
    "${MB_OWN_VERDICT:-foreign}" "${MB_OWN_REASON:-搬家前占位}" || die "占位的产物移不走，本轮不动（不覆盖别人的东西）" 1
fi
log "· 搬家：mv $SCRATCH_APK  →  $APK"
log "    （scratch 是两条线共用的 gradle 落地区，**它不是要装的那颗**；权威目录才是本条线的产物位置）"
mv -- "$SCRATCH_APK" "$APK" || die "原子 mv 失败：$SCRATCH_APK → $APK（没搬成就不算产物，本轮判失败；共用那颗我们不动）" 1
MOVED_SHA="$(mb_sha256 "$APK")"
[ "$MOVED_SHA" = "$NEW_SHA" ] || die "搬家后 sha256 复核不过：搬之前 $NEW_SHA，搬之后 ${MOVED_SHA:-读不出} —— 权威目录里这颗不是我刚验过的那一颗，本轮判失败" 1
MOVED_SIZE="$(stat -c %s "$APK" 2>/dev/null || echo 0)"
[ "$MOVED_SIZE" = "$NEW_SIZE" ] || die "搬家后大小变了（$NEW_SIZE → $MOVED_SIZE）—— 复核不过，本轮判失败" 1
mb_badging "$APK" || die "搬家后 aapt 读不出权威产物的清单 —— 无自证的包不许上岗" 1
[ "$MB_BADGE_PACKAGE" = "$EXPECTED_PACKAGE" ] || die "搬家后包名变成 $MB_BADGE_PACKAGE，期望 $EXPECTED_PACKAGE —— 复核不过" 1
[ "$MB_BADGE_VERSION_NAME" = "$MB_BUILD_ID" ] || die "搬家后 versionName 变成 $MB_BADGE_VERSION_NAME，本轮预留 $MB_BUILD_ID —— 复核不过" 1
if [ -n "${MB_VERSION_CODE:-}" ]; then
  [ "$MB_BADGE_VERSION_CODE" = "$MB_VERSION_CODE" ] || die "搬家后 versionCode 变成 $MB_BADGE_VERSION_CODE，本轮预留 $MB_VERSION_CODE —— 复核不过" 1
fi
log "· 搬家成功：sha256 复核通过（$MOVED_SHA）+ aapt 实况仍是本轮身份 ⇒ 权威产物 = $APK"
if [ -e "$SCRATCH_APK" ]; then
  log "· 注意：scratch 上现在又有一颗 $SCRATCH_APK —— 那是**别人**在构建期间放进去的，我们没动它（下次构建会 mv 进 quarantine 留证）"
else
  log "· scratch 已腾空（$SCRATCH_APK 不存在）—— **别去那儿找本轮产物**，共用地随时可能被另一条线占"
fi

# ── 产物自证 sidecar（六项必备：sha256 / versionName / package / mtime / gitHead / capability）──
# capability 这一项是 2026-12-01 加的（老板：「智能体、复刻的能力为什么经常打包还会经常丢」）。
# 它由 `scripts/verify_capability_manifest.mjs --emit` 从**构建输入**（Dart 源里的注册表 / 工具常量 /
# 装配调用点）算出来，**不读任何 UI 展示用的东西** —— 屏幕上写着有、端上没读，那种假开关就是这么来的。
export MB_SC_SHA="$NEW_SHA" MB_SC_PACKAGE="$MB_BADGE_PACKAGE" MB_SC_VERSION_NAME="$MB_BADGE_VERSION_NAME"
export MB_SC_VERSION_CODE="${MB_BADGE_VERSION_CODE:-0}" MB_SC_GIT_HEAD="${GIT_HEAD:-unknown}" MB_SC_DIRTY="${GIT_DIRTY:-}"
export MB_SC_EPOCH_MINUTE="$(mb_epoch_minute_now)" MB_SC_BUILT_AT="$BUILD_STARTED"
export MB_SC_MINTED_AT="$BUILD_STARTED" MB_SC_ID_SOURCE="${MB_ID_SOURCE:-unknown}" MB_SC_ID_BASELINE="${MB_ID_BASELINE:-0}"
export MB_SC_ID_REASON="${MB_ID_REASON:-}" MB_SC_INPUT_FINGERPRINT="${FP_NOW:-}" MB_SC_REUSED=0
export MB_SC_BUILDER="scripts/agent_build.sh $SCRIPT_VERSION" MB_SC_SUFFIX="$SUFFIX"
export MB_SC_ARGS="${FLUTTER_ARGS[*]:-}${MB_BASE_URL:+ MB_BASE_URL=$MB_BASE_URL}"
# 位置自证三项：sidecar 自己写清"我是哪条线的、权威位置在哪、从哪个 scratch 搬来的"。
# 校验侧据此认出"躺在共用 scratch 上的那颗不是权威产物"（今天的装错包形状），也方便事后对账。
export MB_SC_LINE_ID="$LINE_ID" MB_SC_AUTH_PATH="$APK" MB_SC_SCRATCH_PATH="$SCRATCH_APK"

# ① 算能力清单（构建输入侧真值）→ 写进 sidecar
if ! MB_SC_CAPABILITY_JSON="$(mb_capability_emit)"; then
  if [ "${MB_ALLOW_NO_CAPABILITY:-0}" = "1" ]; then
    log "⚠ 没有 node / 算不出能力清单，且 MB_ALLOW_NO_CAPABILITY=1 —— 本轮 sidecar 不带 capability，"
    log "  这颗包**无法自证能力**，--check 与装包侧会按陌生产物处置（移进 quarantine，不删）。"
    MB_SC_CAPABILITY_JSON=""
  else
    die "算不出能力清单（node 不在，或 scripts/verify_capability_manifest.mjs 报错）。能力自证是本轮闸门的一部分，" \
        "确认知道自己在干什么才用 MB_ALLOW_NO_CAPABILITY=1 跳过。" 2
  fi
fi
export MB_SC_CAPABILITY_JSON
CAP_SUMMARY="$(printf '%s' "$MB_SC_CAPABILITY_JSON" | (command -v python3 >/dev/null 2>&1 && python3 -c '
import json,sys
d=json.load(sys.stdin)
t=d.get("tools",[])
mounted=[x["name"] for x in t if x.get("mounted")]
s=d.get("skills",{})
print("档位 智能体=%s 复刻=%s ｜ 工具 %s 把（含 %s）｜ skills 注入下限 %s（内置 %s，下发有人拉=%s）" % (
  d.get("agentTier",{}).get("assembled") and d.get("agentTier",{}).get("wiredIntoApp"),
  d.get("replicaTier",{}).get("present"),
  len(mounted),
  ", ".join(n for n in ("knowledge.web_search","agent.ask_user","music.propose_generate") if n in mounted) or "无必需项",
  s.get("injectedMin"), s.get("builtinCount"), s.get("serverMerge",{}).get("wired")))
' || echo '(没 python3，看 sidecar)') || true)"
log "· 能力清单（从构建输入算）：${CAP_SUMMARY}"

SIDECAR="$(mb_write_sidecar "$APK")" || die "sidecar 写不出来" 1
[ -n "${MB_VERSION_CODE:-}" ] && mb_ledger_seal "$LEDGER" "$MB_VERSION_CODE" "$MB_VERSION_NAME" "$GIT_SHORT" "$NEW_SHA" "$EXPECTED_PACKAGE" "$FP_NOW"

# 写完立刻回读一遍自证（写完就错，比不写还坏）
[ "$(mb_sidecar_get "$SIDECAR" sha256)" = "$NEW_SHA" ] || die "sidecar 回读的 sha256 对不上，sidecar 本身不可信" 1
[ "$(mb_sidecar_get "$SIDECAR" versionName)" = "$MB_BADGE_VERSION_NAME" ] || die "sidecar 回读的 versionName 对不上" 1
if [ -n "$MB_SC_CAPABILITY_JSON" ]; then
  mb_sidecar_has_field "$SIDECAR" capability || die "sidecar 回读不到 capability 块 —— 能力无从自证的包不许上岗" 1
  # ② 机检"能力齐不齐"：清单缺档位 / 缺必需工具 / skills 注入为 0 / versionName 不合形状 /
  #    versionCode 不比 ledger 上一轮大 / 包体 sha 与 sidecar 不符 ⇒ 非零。
  #    **故意放在 ON_TRAP 还没关之前**：非零退出会触发 cleanup_on_failure 把这颗产物**移开**（mv 进
  #    quarantine，永不 rm）—— 半成品留在共用产物路径上，比构建失败危险得多（它看起来像成功）。
  if ! mb_capability_verify "$APK" "$EXPECTED_PACKAGE" "$SIDECAR" "$LEDGER"; then
    die "能力清单机检没过（上面是红字原文）—— 本轮产物已随非零退出被移进 quarantine，不许往设备上装" 1
  fi
  log "· 能力清单机检：通过（档位 / 必需工具 / skills 注入数 / 身份单调性 / sidecar↔构建输入 全对得上）"
fi

ON_TRAP=0
mb_unlock || true
log ""
log "✓ 本轮完成。**权威产物（要装的就是这一颗）**：$APK"
log "  sha256       $NEW_SHA"
log "  package      $MB_BADGE_PACKAGE"
log "  versionName  $MB_BADGE_VERSION_NAME"
log "  versionCode  ${MB_BADGE_VERSION_CODE:-?}（来源：${MB_ID_SOURCE:-?}，台账历史最大号 ${MB_ID_BASELINE:-?}；**不是墙钟**）"
log "  mtime        $(date -d "@$NEW_MTIME" '+%F %T')"
log "  gitHead      ${GIT_HEAD:-unknown}$( [ -n "${GIT_DIRTY:-}" ] && [ "${GIT_DIRTY:-0}" != "0" ] && printf '（工作区有 %s 个未提交改动 —— 屏幕上的号只到 HEAD，未提交的部分不在这个号里）' "$GIT_DIRTY" )"
log "  sidecar      $SIDECAR（lineId=$LINE_ID, authoritativePath=$APK, scratchPath=$SCRATCH_APK）"
log "  ledger       $LEDGER"
log "  身份不变量    新产物：身份里无时间戳 + versionCode == 台账为该身份登记的那个号；legacy 产物才验 versionCode*60==epoch(12 位戳)。--check 都验"
log ""
log "✗ 别再碰这个：$SCRATCH_APK"
log "  它是 gradle 的落地区（两条线共用），本轮产物已经 mv 走；上面此刻躺着的任何一颗都属于别人 —— 只能移走不能删，"
log "  更**不许**拿它去装。今天装错包就是抓了这颗，别重演。"
log ""
log "  下游装包前自证核验（**别看文件名，只认权威那颗 + sidecar 六项：sha256/versionName/package/mtime/gitHead/capability**）："
log "    bash scripts/agent_build.sh --check                      # 默认就是权威那颗"
log "    bash scripts/mb_apk_identity.sh verify '$APK' '$EXPECTED_PACKAGE' '$LEDGER' '$SHARED_LEDGER'"
if [ -n "$INSTALL_TARGET" ]; then
  # **构建路径也必须真的去装**。2026-12-02 实测踩过：`--install <目标>` 在复用分支里会装，但**全新构建那条路
  # 只打印"怎么装"的指南就 rc=0 结束**（--help 第 64 行明明写着"构建后装到该设备"）—— 于是我以为 K90 装上了，
  # 设备上躺着的还是 15 分钟前那颗脏包。静默不装比报错危险得多：看日志的人以为成了，验收机拿的是旧包。
  log ""
  log "· 本轮带了 --install ⇒ 构建完成后装到 $INSTALL_TARGET；装之前**再核一次** sha256"
  log "  （防「校验通过 → 两次拷贝之间被重编 → 装了别人的」那一次事故）："
  run_check "$APK" || die "临装前复验不过：权威产物在校验之后被动过，这轮不装" 1
  verify_install "$INSTALL_TARGET" "$MB_VERSION_NAME" "$MB_VERSION_CODE" || exit 1
else
  log "  装（**回读五件套**，adb 的 Success 不算数：身份/号/lastUpdateTime/设备侧字节逐字/前台用户可用性）："
  log "    bash scripts/agent_build.sh --verify --install <adb目标>   # 或直接：adb -s <目标> install -r '$APK' 然后回读 dumpsys"
  log ""
  reinstall_guide
fi
log "· 屏幕对账：「我的」页最底部那行应显示 $MB_BUILD_ID $EXPECTED_PACKAGE，长按可复制"
