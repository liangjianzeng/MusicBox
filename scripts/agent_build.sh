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
#   ⇒ 现在：身份由**预留的 epoch 分钟**派生（versionCode = 那个分钟数，versionName = <git>-<该分钟的 yyyyMMddHHmm>），
#     ledger 保证每个 M 只用一次 ⇒ versionCode 严格递增、versionName 每轮必不同（同分钟连编/NTP 回拨/HEAD 不动都顶得住）；
#     「adb 回 Success」不再算装成功 —— 装前装后都要回读 `dumpsys package` 的 versionName + lastUpdateTime 双确认。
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
#   bash scripts/agent_build.sh --install <adb目标>                # 构建后装到该设备，装前装后回读 dumpsys 双确认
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
MODE="build"; INSTALL_TARGET=""; CHECK_APK=""; CHECK_GIVEN=0; FLUTTER_ARGS=(); POSITIONAL=()
while [ $# -gt 0 ]; do
  case "$1" in
    --check|--dry-run) MODE="check"; shift ;;
    --sweep)           MODE="sweep"; shift ;;
    --verify)          MODE="verify"; shift ;;
    --paths)           MODE="paths"; shift ;;
    --reinstall-guide) MODE="guide"; shift ;;
    --install)         INSTALL_TARGET="${2:-}"; [ -n "$INSTALL_TARGET" ] || { echo "✗ --install 要带 adb 目标（IP:5555 或序列号，型号名不能当 -s 参数）" >&2; exit 2; }; shift 2 ;;
    --apk)             CHECK_APK="${2:-}"; [ -n "$CHECK_APK" ] || { echo "✗ --apk 要带路径" >&2; exit 2; }; CHECK_GIVEN=1; shift 2 ;;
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
  1) 首选：换身份重编再 -r。本脚本每轮的 versionName/versionCode 都不同（预留的 epoch 分钟，ledger 保证不重号），
     所以正常流程根本撞不到"同版本被跳过"。跑：bash scripts/agent_build.sh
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
  local git now_min
  git="$(mb_git_short "$ROOT")"; now_min="$(mb_epoch_minute_now)"
  log "· 身份规则：versionCode = epoch 分钟（现在 $now_min，上界 ${MB_VERSION_CODE_MAX}≈公元 6053 年）"
  log "            versionName = <git 短哈希|unknown>-<该分钟的 yyyyMMddHHmm@${MB_TZ}>"
  log "            两者同源于同一个预留分钟 M；ledger 保证 M 只用一次 ⇒ versionCode 严格递增、versionName 每轮必不同"
  log "· 下一轮将要预留的身份：${git}-$(mb_stamp_of_minute "$now_min")  (versionCode=$now_min, git=$git)"
  if [ -f "$LEDGER" ]; then
    log "· ledger（本条线）：$LEDGER（用过的最大 M=$(mb_ledger_last_minute "$LEDGER")，共 $(grep -cv '^#' "$LEDGER" 2>/dev/null || echo 0) 行）"
    mb_ledger_audit "$LEDGER" || rc=1
  else
    log "· ledger（本条线）：还没有（$LEDGER 不存在）—— 首次构建后生成"
  fi
  if [ -f "$SHARED_LEDGER" ]; then
    log "· ledger（共用 scratch 上的历史账本，**只读**）：$SHARED_LEDGER 最大 M=$(mb_ledger_last_minute "$SHARED_LEDGER") —— 预留时与本轮账本一起托住下限，换目录不会让 versionCode 倒退"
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
    # 恒等式：versionCode*60 == epoch(versionName 的 12 位戳) —— 身份串与号同源，编不出第二个值
    if [ -n "${MB_OWN_VERSION_NAME:-}" ] && [ "$MB_OWN_VERSION_NAME" != "unknown-unknown" ]; then
      local stamp; stamp="${MB_OWN_VERSION_NAME#*-}"
      local m2; if m2="$(mb_minute_of_stamp "$stamp")"; then
        [ "$m2" = "${scode:-}" ] || { log "✗ 恒等式不成立：versionCode=$scode 但 versionName 戳解出 $m2"; rc=1; }
        [ "$m2" = "${em:-}" ] || { log "✗ 恒等式不成立：sidecar.epochMinute=$em 与 versionName 戳 $m2 不符"; rc=1; }
      else log "✗ versionName 的 12 位戳解不出时刻：$stamp"; rc=1; fi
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
device_dumpsys() { "$ADB_BIN" -s "$1" shell dumpsys package "$EXPECTED_PACKAGE" 2>&1; }
device_grep() { printf '%s\n' "$1" | grep -E "$2" | head -5; }

verify_install() {  # <target> <期望versionName> <期望versionCode>
  local target="$1" want_vn="$2" want_vc="$3"
  command -v "$ADB_BIN" >/dev/null 2>&1 || die "找不到 adb（$ADB_BIN；MB_ADB=/path/to/adb 可指定）" 2
  local state; state="$("$ADB_BIN" -s "$target" get-state 2>&1 | tr -d '\r')" || true
  [ "$state" = "device" ] || die "设备 $target 不在可装状态（get-state=$state）。先亮屏解锁/确认 adb 目标（网络机是 IP:5555，USB 是序列号，型号名不能当 -s 参数）" 1
  log "· 装前设备上现在是什么（dumpsys 原文，grep versionName/versionCode/lastUpdateTime）："
  local before; before="$(device_dumpsys "$target" || true)"
  local blines; blines="$(device_grep "$before" 'versionName=|versionCode=|lastUpdateTime=')"
  if [ -z "$blines" ]; then
    printf '    （dumpsys package %s 里没有 versionName —— 这台没装过本包）\n' "$EXPECTED_PACKAGE" >&2
    if [ "${MB_ALLOW_FRESH_INSTALL:-0}" = "1" ]; then
      log "  ⚠ MB_ALLOW_FRESH_INSTALL=1：继续走**全新安装**。MIUI 上全新安装是那条"连对话框都不出"的危险路，"
      log "    装失败**不许**再 uninstall/pm clear（那会把本地数据一并带走），停下来交给人处理。"
    else
      printf '✗ 设备上查不到 %s 的安装记录 —— 判**不可装**并退出非零。\n' "$EXPECTED_PACKAGE" >&2
      printf '  查不到就没法做"装前 vs 装后"对账，而全新安装在这台 MIUI 上是把 app 弄没的那条路（今天下午就这么丢过一台）。\n' >&2
      printf '  要确实装全新机：显式加 MB_ALLOW_FRESH_INSTALL=1，并且先跟设备的主人打招呼。\n' >&2
      return 1
    fi
  else
    printf '%s\n' "$blines" | sed 's/^/    /'
  fi
  local cur_vn cur_vc cur_lu
  cur_vn="$(printf '%s\n' "$blines" | sed -n 's/.*versionName=\([^ ]*\).*/\1/p' | head -1)"
  cur_vc="$(printf '%s\n' "$blines" | sed -n 's/.*versionCode=\([0-9]*\).*/\1/p' | head -1)"
  cur_lu="$(printf '%s\n' "$blines" | grep -m1 'lastUpdateTime=' | tr -d '[:space:]')"
  if [ "$cur_vn" = "$want_vn" ]; then
    printf '✗ 设备上已经装着本轮的 versionName=%s —— 这一轮没有新东西可装；同版本 -r 会被 PackageManager 静默跳过而 adb 照样回 Success（就是今天中午那个坑）。\n' "$cur_vn" >&2
    printf '  重新构建拿一个新身份再装（本脚本每轮身份都不同）。\n' >&2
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
  # ── adb 回 Success **不算装成功**：一律以设备侧回读为准 ──
  log "· 装后回读（versionName 逐字相等 + versionCode 相等 + lastUpdateTime 必须比装前变大）："
  local after; after="$(device_dumpsys "$target" || true)"
  local alines; alines="$(device_grep "$after" 'versionName=|versionCode=|lastUpdateTime=')"
  printf '%s\n' "${alines:-    （回读为空 —— 包没落地）}" | sed 's/^/    /'
  local new_vn new_vc new_lu
  new_vn="$(printf '%s\n' "$alines" | sed -n 's/.*versionName=\([^ ]*\).*/\1/p' | head -1)"
  new_vc="$(printf '%s\n' "$alines" | sed -n 's/.*versionCode=\([0-9]*\).*/\1/p' | head -1)"
  new_lu="$(printf '%s\n' "$alines" | grep -m1 'lastUpdateTime=' | tr -d '[:space:]')"
  local fail=0
  [ "$new_vn" = "$want_vn" ] || { printf '✗ 装后 versionName=%s，本轮要的是 %s —— adb 回的是 Success，但设备上不是这颗包\n' "${new_vn:-空}" "$want_vn" >&2; fail=1; }
  [ "$new_vc" = "$want_vc" ] || { printf '✗ 装后 versionCode=%s，本轮要的是 %s\n' "${new_vc:-空}" "$want_vc" >&2; fail=1; }
  if [ "$new_vn" = "$want_vn" ] && [ "$new_lu" = "$cur_lu" ] && [ -n "$cur_lu" ]; then
    printf '✗ versionName 对上了但 lastUpdateTime 纹丝不动（%s）—— PackageManager 把这次 -r 跳过了，等于没装\n' "$cur_lu" >&2; fail=1
  fi
  [ -z "${out+x}" ] || printf '%s\n' "$out" | grep -qiE '^(Success|Performing Streamed Install$)' || true
  if [ "$fail" = 0 ]; then
    log "✓ 装成功（设备侧回读双确认）：$new_vn / versionCode=$new_vc / ${new_lu:-lastUpdateTime 未知}"
    return 0
  fi
  printf '✗ 判定 FAIL：adb 的输出（上面那几行）不算数，按下面这条安全路走，别自己去 uninstall：\n' >&2
  reinstall_guide >&2
  return 1
}

# ─────────────────────────────────────────────────────────────────────────────
# 模式二/三：sweep（只移不建）与 build（唯一正路）
# ─────────────────────────────────────────────────────────────────────────────
if [ "$MODE" = check ]; then
  run_check "$CHECK_APK"; exit $?
fi
if [ "$MODE" = verify ]; then
  # --verify / --verify --install 只认权威那颗：$APK 是 line-scoped 的，共用 scratch 上那颗从来不在候选里
  run_check "$APK" || exit 1
  [ -n "$INSTALL_TARGET" ] || { log "· --verify 只核验不装（要装就加 --install <adb目标>）；核验的是权威产物 $APK"; exit 0; }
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

# ── 进临界区：两把锁，顺序固定（先 scratch 后 line，两处同序就不会互锁死）────────────
# 撞锁**只让路不杀人**：本脚本从不 kill 任何进程（要杀也只按 pid 文件 + kill -0 确认，见 CONTRACTS.md）。
mb_lock "$LOCK_SCRATCH" || die "拿不到 scratch（共用落地区）的锁，本轮不编（本脚本不会去杀持锁的那个进程，只让路）" 1
mb_lock "$LOCK_LINE"    || die "拿不到权威目录的锁，本轮不编（同上，只让路）" 1
# EXIT 时**一定**解锁（早退也不能把锁留在盘上让别人干等）；僵尸产物由 cleanup_on_failure 负责移开（不删）。
trap 'rc=$?; cleanup_on_failure "$rc"; mb_unlock || true' EXIT
ON_TRAP=1

mkdir -p "$(dirname "$APK")" || die "建不出权威目录：$(dirname "$APK")" 1

# ── 构建前：两个区域的现场产物都移开留证（**永不 rm**）────────────────────────
sweep_outputs "pre-build"

# ── 账本衔接：换到 line-scoped 目录不等于换掉历史（否则 versionCode 会退回旧分钟重演今天的坑）──
if [ ! -f "$LEDGER" ] && [ -f "$SHARED_LEDGER" ]; then
  log "· 权威 ledger 不存在，从共用 scratch 上的历史账本**复制**一份做正账（原文件一字不动，只读参考）："
  log "    $SHARED_LEDGER  →  $LEDGER"
  cp -p -- "$SHARED_LEDGER" "$LEDGER" || die "复制历史账本失败：$SHARED_LEDGER → $LEDGER" 1
fi

# ── 预留本轮身份（洞 1 的正解；共用历史账本一起参与"严格大于 + 不许重号"）───────
GIT_SHORT="$(mb_git_short "$ROOT")"
GIT_HEAD="$(cd "$ROOT" && timeout 10 git rev-parse HEAD 2>/dev/null | tr -d '[:space:]')" || GIT_HEAD=""
GIT_DIRTY="$(cd "$ROOT" && timeout 10 git status --porcelain 2>/dev/null | head -20 | wc -l | tr -d ' ')" || GIT_DIRTY=""
mb_reserve_identity "$LEDGER" "$GIT_SHORT" "$SHARED_LEDGER" || die "预留构建身份失败" 1
export MB_BUILD_ID MB_VERSION_CODE MB_APP_ID_SUFFIX="$SUFFIX" MB_APP_ID="$EXPECTED_PACKAGE"
BUILD_STARTED="$(date '+%Y-%m-%dT%H:%M:%S%z')"
BUILD_START_EPOCH="$(date +%s)"
log "· 本轮身份：versionName=$MB_BUILD_ID  versionCode=$MB_VERSION_CODE（epoch 分钟）  git=${GIT_SHORT}${GIT_DIRTY:+, 未提交改动 ${GIT_DIRTY} 个文件}"
[ "${MB_ID_BUMP:-0}" -gt 0 ] && log "  （ledger 里已有用到 $(( MB_VERSION_CODE - MB_ID_BUMP )) 的记录，本轮往后让了 ${MB_ID_BUMP} 分钟以保证不重号）"
if [ "${MB_NO_MONOTONIC_CODE:-0}" = "1" ]; then
  log "⚠ MB_NO_MONOTONIC_CODE=1：本轮不动 versionCode（沿用 pubspec 的 flutter.versionCode）—— 同版本 -r 会被静默跳过，只在特殊对账时用"
  unset MB_VERSION_CODE
else
  mb_ledger_record "$LEDGER" "$MB_VERSION_CODE" "$MB_BUILD_ID" "$GIT_SHORT" "$EXPECTED_PACKAGE" "planned"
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
# 与本轮之前移开的任何一颗都不许同 sha（同 sha = 压根没重新出包）—— 两个 quarantine 都要查
for QD in "$QUARANTINE" "$LINE_QUARANTINE"; do
  [ -d "$QD" ] || continue
  while IFS= read -r q; do
    [ -f "$q" ] || continue
    if [ "$(mb_sha256 "$q")" = "$NEW_SHA" ]; then
      die "产物与 $QD 里的 $(basename "$q") sha256 完全相同（$NEW_SHA）—— 构建其实没重新出包，别装" 1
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
if [ -n "${MB_VERSION_CODE:-}" ] && ! grep -qE "^${MB_VERSION_CODE}\|${MB_BUILD_ID//./\\.}\|" "$LEDGER" 2>/dev/null; then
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
export MB_SC_EPOCH_MINUTE="${MB_VERSION_CODE:-0}" MB_SC_BUILT_AT="$BUILD_STARTED"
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
[ -n "${MB_VERSION_CODE:-}" ] && mb_ledger_seal "$LEDGER" "$MB_VERSION_CODE" "$MB_BUILD_ID" "$GIT_SHORT" "$NEW_SHA" "$EXPECTED_PACKAGE"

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
log "  versionCode  ${MB_BADGE_VERSION_CODE:-?}（epoch 分钟；本轮严格大于上一轮）"
log "  mtime        $(date -d "@$NEW_MTIME" '+%F %T')"
log "  gitHead      ${GIT_HEAD:-unknown}$( [ -n "${GIT_DIRTY:-}" ] && [ "${GIT_DIRTY:-0}" != "0" ] && printf '（工作区有 %s 个未提交改动 —— 屏幕上的号只到 HEAD，未提交的部分不在这个号里）' "$GIT_DIRTY" )"
log "  sidecar      $SIDECAR（lineId=$LINE_ID, authoritativePath=$APK, scratchPath=$SCRATCH_APK）"
log "  ledger       $LEDGER"
log "  身份恒等式    versionCode*60 == epoch(versionName 的 12 位戳, $MB_TZ) ；--check 会验它"
log ""
log "✗ 别再碰这个：$SCRATCH_APK"
log "  它是 gradle 的落地区（两条线共用），本轮产物已经 mv 走；上面此刻躺着的任何一颗都属于别人 —— 只能移走不能删，"
log "  更**不许**拿它去装。今天装错包就是抓了这颗，别重演。"
log ""
log "  下游装包前自证核验（**别看文件名，只认权威那颗 + sidecar 六项：sha256/versionName/package/mtime/gitHead/capability**）："
log "    bash scripts/agent_build.sh --check                      # 默认就是权威那颗"
log "    bash scripts/mb_apk_identity.sh verify '$APK' '$EXPECTED_PACKAGE' '$LEDGER' '$SHARED_LEDGER'"
log "  装（回读双确认，adb 的 Success 不算数）："
log "    bash scripts/agent_build.sh --verify --install <adb目标>   # 或直接：adb -s <目标> install -r '$APK' 然后回读 dumpsys"
log ""
reinstall_guide
log "· 屏幕对账：「我的」页最底部那行应显示 $MB_BUILD_ID $EXPECTED_PACKAGE，长按可复制"
