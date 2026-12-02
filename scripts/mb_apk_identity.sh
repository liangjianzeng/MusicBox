#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# scripts/mb_apk_identity.sh —— 「这颗 apk 是谁的、是哪一次构建」的单一真源
#
# 为什么单独成文件（2026-11-30 两条真事故逼出来的）：
#  ① 装包侧与构建侧必须用**同一套**判定，否则各写各的就会出现「构建侧说是我的、装包侧信了别人的」。
#     今天下午同一个 app-debug.apk 在两次拷贝之间被另一条线重编，装包侧按文件名认人 → 把别人的包装上了小米13。
#  ② `src/app/build/app/outputs/flutter-apk/app-debug.apk` 是**两条线共用**的路径。谁都可以往那儿放包，
#     所以"路径里有个 apk" 这件事本身不携带任何归属信息。归属只能从包体里读（aapt）+ 从 sidecar 里对（sha256）。
#     今天下午另一回：同一颗 app-debug.apk 在我方两次拷贝之间被另一条线重编 —— 判定时是绿的、装上去是别人的代码。
#     ⇒ 共用路径上永远赢不了，只能**离开它**（见下面「一条线一个权威产物目录」）。
#
# 一条线一个权威产物目录（2026-12-01 老板拍板，公约正文见 CONTRACTS.md「一条线一个工作区、一条线一颗权威产物」）：
#   · **scratch（一次性落地区）** = gradle/flutter 硬编码的 `…/flutter-apk/app-debug.apk`。它必然是共用路径
#     （改它要动 `src/app/android/build.gradle:8` 的 `rootProject.buildDir`，不在本条线改动面内），
#     所以它**只是 gradle 写字的地方**：永不作为"要装的那颗"、永不与别人争它、上面出现的一律先当别人的东西。
#   · **权威产物（line-scoped）** = `…/flutter-apk/<lineId>/app-debug.apk`（本条线 lineId 缺省 `agent`），
#     由唯一构建入口在 sha256 复核通过后**原子 mv** 进去，配 sidecar + ledger。**校验 / 安装 / 自证只认这一颗。**
#   · 两条路径都由本文件算（`mb_scratch_*` / `mb_line_*`），别处不许自己拼字符串 —— 拼错一个目录就是今天那次装错包。
#
# 铁律（本文件里一条 rm 都没有，也不许有人以后往里加）：
#   陌生产物一律 **mv 进 quarantine 留证据**，绝不 rm。删别人的产物 = 对方只能重建才能拿回来，
#   那是我们这条线给别人造成的损失（15:02 那次 2174da99… 就是我们 rm 掉的）。
#
# 用法（当库用）：  source scripts/mb_apk_identity.sh
# 用法（当工具用）：bash scripts/mb_apk_identity.sh <paths|verify|classify|identity|aapt-path> [参数…]
#
# 只读命令：paths / verify / classify / identity / aapt-path —— 什么都不改，供任何一条线自查（等价 --check）。
# ─────────────────────────────────────────────────────────────────────────────

# ── 构建身份的形状（V1，2026-12-02 老板拍板：「版本 = 内容的函数，不是构建的副产品」）──────
# 定稿（tmp/version-management-plan.md 的 V1 + CONTRACTS.md「版本=内容的函数」条目）：
#     versionName = <git 短哈希> + 「-dirty」(工作区脏时才有) + 「·<lineId>」
#     例：`8098209·agent` / `8098209-dirty·agent`
#     versionCode = **从台账派生的确定性整数**：同一 (commit, dirty, lineId) 若台账里已有 ⇒ 复用那个号（不 mint）；
#                   新才取「台账历史最大值 + 1」，且必须**严格大于所有历史号**（倒退＝MIUI 静默跳过，踩过）。
#   ⇒ **身份里一个时间戳都没有**。时间只进 sidecar / ledger 的审计字段（builtAt / mintedAt），不参与身份。
# 为什么必须把 yyyyMMddHHmm 从身份里彻底拿掉（2026-12-02 实测）：一个 commit `8098209` 在同一天被连出
#   三个版本号（29936423→29936547→29936679），`versionName` 跟着变 …-202612021427 / -202612021639 ——
#   号与串都从**墙上时钟**派生 ⇒ 每重跑一次构建就"新出一版"，机器上/账本里/屏幕上三处都对不上账。
# 端侧接缝（说清，别靠猜）：lib/features/me/build_number.dart 的 _gitStamp 只决定屏幕上那一格
#   **变不变灰**（hasGitIdentity，纯样式），显示内容恒等于安装清单里的 versionName（label = versionName 空格 包名）
#   ⇒ 换形状不会让那一格空白或崩，也不会谎报；它认不认新形状属 V2（build_info.dart）的改动面，本轮不动那个文件。
MB_ID_SEP='·'                        # 中点 U+00B7：身份里"哪条线"的分隔符。不许换成 ASCII（会和 git 段的 `-` 混）
MB_ID_RE_CANON='^([0-9a-fA-F]{7,40}|unknown)(-dirty(\+[0-9a-f]{6})?)?·[A-Za-z0-9][A-Za-z0-9._-]{0,31}$'
# **V1 补（2026-12-02 二稿，lead 拍板「取更硬的那一种」）**：dirty 构建的身份里必须并上**构建输入指纹前 6 位**，
#   形如 `8098209-dirty+444903·agent`。为什么必须并：身份 = (commit, dirty, lineId) 在**脏树**下对"内容变了"不敏感 ——
#   今天实测：同一身份 `8098209-dirty·agent`/同一个号 29936680 底下躺着两份字节（a94b70ab → 504ade4b），
#   「我的」那一格两版**完全同名**，人工验收机拿到哪一颗没人知道 —— 这正是老板"版本混乱"的体感来源。
#   不靠 `--force-revision` 手工抬号遮：内容变了身份就变，号就从台账跟着变；**同内容重跑仍复用**（复用腿一条不松）。
#   `+fp6` 只许出现在 `-dirty` 之后（干净构建的内容就是那个 commit，不需要也不许带）；6 位是从 64 位全指纹里取的，
#   取 6 位是为了屏幕上一格念得完，全指纹仍逐字进 sidecar/台账的 buildInputFingerprint 列并被机检逐字比。
#   取 6 位不会撞上"≥8 位连续数字"那道时间戳护栏（最多 6 位）。
# **只用于认旧物**：2026-12-02 之前那份 `<git>-<12 位分钟戳>` 仍是我们这条线编的（ledger 里有它的记录），
# 换形状那一刻不许把自己的历史判成 foreign 再 mv 走 —— 那是拿刀砍自己上一轮。
# **派生新身份一律走 MB_ID_RE_CANON**，拿 LEGACY 去 mint 就是违约（V1：身份里不许出现时间戳）。
MB_ID_RE_LEGACY='^([0-9a-fA-F]{7,40}|unknown)-[0-9]{12}$'
MB_ID_RE="$MB_ID_RE_CANON|$MB_ID_RE_LEGACY"
# versionCode 上界：Android 硬上限 2^31-1。Google Play 另有 2_100_000_000 的上限，
# 但本值只进 debug 变体（release 恒为 flutter.versionCode），走 adb 侧载，不碰 Play。
MB_VERSION_CODE_MAX="${MB_VERSION_CODE_MAX:-2147483647}"
MB_TZ="${MB_TZ:-Asia/Shanghai}"
# 被 source 的库也要知道仓库根在哪：`agent_build.sh` 会为了 flutter build 把 PWD 切到 src/app，
# 那时靠 `$PWD/scripts/...` 去找能力清单脚本必然找不到（找不到我把它判成红，不会装绿，但那是一次白红）。
: "${MB_PROJECT_ROOT:=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)}"
export MB_PROJECT_ROOT

# ── 一条线一条路径：scratch（共用落地区）与权威产物（line-scoped）的**唯一真源** ──────────
# 为什么必须在这里算：今天装错包的那次，就是"谁去抓哪一颗"由人肉决定 —— 日志里只写了一个路径，
# 下一个 agent 抓了共用那颗。下面这组函数是唯一出口：agent_build.sh / verify_capability_manifest.mjs /
# line_workspace.sh / 任何自查都从这里取，两条路径在日志与 sidecar 里各写各的、不许混称。
#   MB_LINE_ID          本条线 id，缺省 agent（决定权威目录名，也出现在 sidecar.lineId）
#   MB_SCRATCH_DIR_OVERRIDE  只给排障/自测用：把 scratch 现场挪到别处（默认 gradle 的硬编码位置）
MB_LINE_ID="${MB_LINE_ID-agent}"
MB_APK_BASENAME="${MB_APK_BASENAME-app-debug.apk}"

mb_valid_line_id() {   # <lineId> → 规范化的 id（stdout）；非法 ⇒ 非零（防路径穿越/带空格的目录名把后面的 mv 玩坏）
  local id="${1:-}"
  printf '%s' "$id" | grep -qE '^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$' || {
    echo "✗ 非法 lineId：'${id}' —— 只许 字母/数字 开头，后接 字母/数字/._- ，总长 1–32（不许 . .. / 空格 反引号 $）" >&2
    return 1
  }
  printf '%s\n' "$id"
}

mb_scratch_dir() {   # gradle 硬编码落地区 = **共用**，两条线都往这儿写 —— 它只是 scratch
  local base="${MB_SCRATCH_DIR_OVERRIDE:-${MB_PROJECT_ROOT:?MB_PROJECT_ROOT 没设}/src/app/build/app/outputs/flutter-apk}"
  printf '%s\n' "${base%/}"
}
mb_scratch_apk()         { printf '%s/%s\n' "$(mb_scratch_dir)" "$MB_APK_BASENAME"; }
mb_scratch_quarantine()  { printf '%s/quarantine\n' "$(mb_scratch_dir)"; }
mb_shared_ledger()       { printf '%s/.mb-identity.ledger\n' "$(mb_scratch_dir)"; }
mb_line_dir()            { printf '%s/%s\n' "$(mb_scratch_dir)" "$(mb_valid_line_id "${MB_LINE_ID-agent}")"; }
mb_line_apk()            { printf '%s/%s\n' "$(mb_line_dir)" "$MB_APK_BASENAME"; }
mb_line_quarantine()     { printf '%s/quarantine\n' "$(mb_line_dir)"; }
mb_line_ledger()         { printf '%s/.mb-identity.ledger\n' "$(mb_line_dir)"; }
mb_line_lock()           { printf '%s/.mb-build.lock\n' "$(mb_line_dir)"; }
mb_scratch_lock()        { printf '%s/.mb-build.lock\n' "$(mb_scratch_dir)"; }

# 把两条路径 + 账本 + quarantine 一次打全（日志/CLI 都用它，别让下一个 agent 猜哪颗是要装的）
mb_print_paths() {
  local d="${1:-}"
  [ -n "$d" ] && printf '%s\n' "$d"
  printf '  lineId            : %s\n' "${MB_LINE_ID-agent}"
  printf '  scratch（共用落地，**不是要装的那颗**）: %s\n' "$(mb_scratch_apk)"
  printf '  权威产物（只认这颗）                    : %s\n' "$(mb_line_apk)"
  printf '  权威 sidecar                            : %s\n' "$(mb_sidecar_path "$(mb_line_apk)")"
  printf '  权威 ledger                             : %s\n' "$(mb_line_ledger)"
  printf '  共用 ledger（只读历史，算单调性下限）   : %s\n' "$(mb_shared_ledger)"
  printf '  scratch quarantine（只 mv 不 rm）       : %s\n' "$(mb_scratch_quarantine)"
  printf '  权威 quarantine（只 mv 不 rm）          : %s\n' "$(mb_line_quarantine)"
}

# ── aapt 定位 ────────────────────────────────────────────────────────────────
# 原脚本只找 `aapt` / `aapt2` / `$ANDROID_HOME/build-tools/aapt` —— 后两条在本机根本不存在
# （ANDROID_HOME 是空的，真 SDK 在 ~/android-sdk/build-tools/<版本>/aapt），结果 badging 一次都没跑成，
# `ACTUAL_PACKAGE` 恒为空 ⇒ 包名硬校验被静默跳过。找不到的话现在**判硬失败**，不再装死。
mb_resolve_aapt() {
  local c dir best="" v
  # 只认 aapt（aapt2 没有 `dump badging` 这一手，拿它读包名会读出空值 → 反而把校验装死）
  for c in "${MB_AAPT:-}" aapt; do
    [ -n "$c" ] || continue
    if command -v "$c" >/dev/null 2>&1; then command -v "$c"; return 0; fi
    [ -x "$c" ] && { echo "$c"; return 0; }
  done
  local candidates=()
  for dir in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}" "$HOME/Android/Sdk" "$HOME/android-sdk" /opt/android-sdk /usr/lib/android-sdk; do
    [ -n "$dir" ] && [ -d "$dir/build-tools" ] && candidates+=("$dir/build-tools")
  done
  # local.properties 里的 sdk.dir 也算（flutter/gradle 实际用的就是它）
  local lp sdkdir
  for lp in "$@" "${MB_LOCAL_PROPERTIES:-}" "${MB_PROJECT_ROOT:-$PWD}/src/app/android/local.properties"; do
    [ -n "$lp" ] && [ -f "$lp" ] || continue
    sdkdir="$(sed -n 's/^[[:space:]]*sdk\.dir[[:space:]]*=[[:space:]]*//p' "$lp" | head -1)"
    [ -n "$sdkdir" ] && [ -d "$sdkdir/build-tools" ] && candidates+=("$sdkdir/build-tools")
  done
  for dir in "${candidates[@]:-}"; do
    [ -n "$dir" ] || continue
    # 版本号从大到小取第一个带 aapt 的（sort -V 做版本序；别用 ls -V —— coreutils 的 ls 没有 -V 短选项）
    best=""
    local v
    while IFS= read -r v; do
      [ -n "$v" ] && [ -x "$dir/$v/aapt" ] && { best="$dir/$v/aapt"; break; }
    done < <(ls -1 "$dir" 2>/dev/null | sort -Vr)
    [ -n "$best" ] && { echo "$best"; return 0; }
  done
  return 1
}

# ── 从包体里读身份（不信日志、不信文件名）────────────────────────────────────
# 出参：MB_BADGE_PACKAGE / MB_BADGE_VERSION_NAME / MB_BADGE_VERSION_CODE / MB_BADGE_RAW
# 返回 0=读到了 package；1=读不到（坏包/非 apk/没 aapt）
mb_badging() {
  local apk="$1" aapt="${MB_AAPT_BIN:-}"
  MB_BADGE_PACKAGE=""; MB_BADGE_VERSION_NAME=""; MB_BADGE_VERSION_CODE=""; MB_BADGE_RAW=""
  [ -f "$apk" ] || return 1
  if [ -z "$aapt" ]; then aapt="$(mb_resolve_aapt)" || return 1; fi
  local out
  out="$("$aapt" dump badging "$apk" 2>/dev/null | grep -m1 -E '^package:' )" || true
  [ -n "$out" ] || return 1
  MB_BADGE_RAW="$out"
  MB_BADGE_PACKAGE="$(printf '%s\n' "$out" | sed -n "s/.*package: name='\([^']*\)'.*/\1/p")"
  MB_BADGE_VERSION_NAME="$(printf '%s\n' "$out" | sed -n "s/.*versionName='\([^']*\)'.*/\1/p")"
  MB_BADGE_VERSION_CODE="$(printf '%s\n' "$out" | sed -n "s/.*versionCode='\([0-9]*\)'.*/\1/p")"
  [ -n "$MB_BADGE_PACKAGE" ]
}

mb_sha256() { [ -f "$1" ] && sha256sum "$1" | awk '{print $1}'; }
mb_mtime()  { stat -c %Y "$1" 2>/dev/null || echo 0; }

# ── 身份推导：**内容的函数**（V1，2026-12-02 重写；旧版"预留一个 epoch 分钟"的算法整体作废）──────
# 规则（写死，别处不许另算；gradle 只认环境变量，绝不再自己算第二遍）：
#   ① versionName = mb_identity_of <git短哈希> <dirty> <lineId> [<构建输入指纹>] —— 由这几样决定，**没有时钟参与**；
#      dirty 时后缀是 `-dirty+<指纹前 6 位>`（V1 补，2026-12-02 lead 拍板）：内容变了身份必须跟着变。
#   ② versionCode 也是这三样的函数：
#        台账里已登记过这个身份 ⇒ **复用**它的号（不 mint）—— 这就是"同一份内容重复构建不重 mint 号"那一刀；
#        台账里没有          ⇒ 取「所有账本（本线 + 共用历史）历史最大值 + 1」，并机检它**严格大于**每一个历史号。
#      倒退是禁区：设备上今天还见过 `1`，账本里已到 `29936679` 量级 ⇒ 任何倒退都会被 MIUI 的 PackageManager
#      静默跳过（adb 照样回 Success），那是已经踩过一次、写进 B1/B2 的坑。
#   ③ --force-revision <原因> 才允许"同一个身份再抬一号"：抬完仍是 max+1，并把原因写进台账（谁、为什么）。
#   ④ 时间只出现在**审计字段**：sidecar 的 builtAt/mintedAt、台账行的时间列 —— 永不进身份、永不进 versionCode 的算法。
#   溢出边界：现在 ≈ 2.99e7，上界 MB_VERSION_CODE_MAX=2147483647（Android 2^31-1），"每次真构建才 +1"用不完。
mb_epoch_minute_now() { echo $(( $(date +%s) / 60 )); }   # **只给审计字段用**，不参与身份

mb_git_short() {
  local root="$1" out=""
  command -v git >/dev/null 2>&1 || { echo unknown; return 0; }
  out="$(cd "$root" 2>/dev/null && timeout 10 git rev-parse --short HEAD 2>/dev/null | tr -d '[:space:]')" || out=""
  if printf '%s' "$out" | grep -qE '^[0-9a-fA-F]{7,40}$'; then echo "$out"; else echo unknown; fi
}
# 未提交改动条数（含未跟踪）。拿不到 git ⇒ 返回非零（**这不是"干净"**，调用方必须看得见"没查成"这件事）
mb_git_dirty_count() {
  local root="$1" out=""
  command -v git >/dev/null 2>&1 || { echo ""; return 1; }
  out="$(cd "$root" 2>/dev/null && timeout 15 git status --porcelain 2>/dev/null | head -400 | wc -l | tr -d ' ')" || return 1
  printf '%s\n' "${out:-0}"
}

# 身份串的唯一算法（**唯一出口**：构建侧 / 机检 / 取证对账都从这里取，不许在别处拼字符串）
mb_identity_of() {  # <git短哈希|unknown> <dirty 0|1> <lineId> [构建输入指纹(6 或 64 位十六进制)] → stdout
  local git="${1:-unknown}" dirty="${2:-0}" line="${3:-agent}" s
  local fp="${4:-${MB_FP_FOR_IDENTITY:-}}"
  printf '%s' "$git" | grep -qE '^([0-9a-fA-F]{7,40}|unknown)$' || { echo "✗ 非法 git 段：'$git'（只许 7–40 位十六进制或 unknown）" >&2; return 1; }
  line="$(mb_valid_line_id "$line")" || return 1
  case "$dirty" in (0|1) ;; *) echo "✗ 非法 dirty：'$dirty'（只许 0/1）" >&2; return 1 ;; esac
  s="$git"
  if [ "$dirty" = "1" ]; then
    # dirty ⇒ **必须**带上构建输入指纹（lead 2026-12-02 拍板）。宁可停下也不发一颗"脏树同名两版"的身份出去：
    # 少这个后缀，屏上就分不出两份字节，台账那一行的 sha 也会与包体脱钩 —— 那是把今天刚修完的病再养回来。
    case "${fp:-}" in
      ''      ) echo "✗ 脏构建必须把构建输入指纹并进身份（V1 补，lead 2026-12-02 拍板），但这一轮没给指纹：
  调用要写成 mb_identity_of <git> 1 <lineId> <fp>，或先 export MB_FP_FOR_IDENTITY=<64 位指纹>
  指纹算不出来就先修指纹（mb_build_input_fingerprint_hex），别发一颗屏上分不出的身份" >&2; return 1 ;;
      [0-9a-f]*[0-9a-f] ) ;;
      *       ) echo "✗ 构建输入指纹形状不合（要 6 或 64 位小写十六进制），拿到的是：'${fp}'" >&2; return 1 ;;
    esac
    if [ "${#fp}" != "6" ] && [ "${#fp}" != "64" ]; then
      echo "✗ 构建输入指纹长度不合（要 6 或 64 位），拿到 ${#fp} 位：'${fp}'" >&2; return 1
    fi
    s="${s}-dirty+${fp:0:6}"
  elif [ -n "${fp:-}" ]; then
    # 干净构建**故意不并指纹**：内容就是那个 commit，并进去只会让同一 commit 因构建机差异长出多个身份。
    :
  fi
  s="${s}${MB_ID_SEP}${line}"
  printf '%s' "$s" | grep -qE "$MB_ID_RE_CANON" || { echo "✗ 派生出的身份不合规范形状（$MB_ID_RE_CANON）：$s" >&2; return 1; }
  # 二次护栏：身份里不许出现任何"像时间戳"的东西（≥8 位连续数字）。V1 那句"身份里不许出现时间戳"就靠这条钉死。
  if printf '%s' "$s" | grep -qE '[0-9]{8,}'; then
    echo "✗ 身份里出现了 ≥8 位连续数字 —— 时间戳混进身份了（V1 禁止）：$s" >&2; return 1
  fi
  printf '%s\n' "$s"
}
mb_is_legacy_identity() { printf '%s' "${1:-}" | grep -qE "$MB_ID_RE_LEGACY"; }   # 只用于**认旧物**

# ── 台账读取：所有账本一起看，否则"换目录 = 换账本 = 给自己发重复号"────────────────
mb_ledger_rows() {   # <ledger> [额外只读账本…] → 数据行原文
  local l
  for l in "$@"; do [ -n "$l" ] && [ -f "$l" ] && grep -v '^#' "$l" 2>/dev/null; done
  return 0
}
mb_ledger_max_code() {   # <ledger> [额外…] → 历史最大 versionCode（没账本 ⇒ 0）
  local mx=0 m _r
  while IFS='|' read -r m _r; do
    case "$m" in (''|*[!0-9]*) continue ;; esac
    [ "$m" -gt "$mx" ] && mx="$m"
  done < <(mb_ledger_rows "$@")
  echo "$mx"
}
# **复用**的真源：同一身份登记过的最大号（--force-revision 抬过号之后，这里返回的就是抬完那个号）
mb_ledger_code_of_identity() {  # <versionName> <ledger> [额外…] → stdout；没登记过 ⇒ 空 + 非零
  local vn="$1"; shift
  local m c best=""
  while IFS='|' read -r m c _rest; do
    case "$m" in (''|*[!0-9]*) continue ;; esac
    [ "$c" = "$vn" ] || continue
    { [ -z "$best" ] || [ "$m" -gt "$best" ]; } && best="$m"
  done < <(mb_ledger_rows "$@")
  [ -n "$best" ] || return 1
  echo "$best"
}
mb_ledger_code_taken_by_other() {  # <code> <versionName> <ledger> [额外…] → 0=这个号被别的身份占着
  local want="$1" vn="$2" m c _r
  while IFS='|' read -r m c _rest; do
    case "$m" in (''|*[!0-9]*) continue ;; esac
    if [ "$m" = "$want" ] && [ "$c" != "$vn" ]; then
      echo "  ↳ 号 $m 在台账里属于身份 '$c'，不是 '$vn' —— 覆盖它就是把别人的登记抹掉" >&2; return 0
    fi
  done < <(mb_ledger_rows "$@")
  return 1
}
mb_ledger_last_minute() { mb_ledger_max_code "$@"; }   # 兼容旧调用点：语义就是"历史最大号"
mb_ledger_floor()       { mb_ledger_max_code "$@"; }
mb_ledger_has_version() {  # <ledger> <versionName>
  local ledger="$1" vn="$2" re
  [ -f "$ledger" ] || return 1
  re="^[0-9]+\|$(printf '%s' "$vn" | sed 's/[][\.^$*+?(){}|]/\\&/g')\|"
  grep -qE "$re" "$ledger"
}
mb_ledger_has_version_any() {  # <versionName> <ledger> [额外账本…] → 任一账本登记过就 0
  local vn="$1"; shift
  local l
  for l in "$@"; do [ -n "$l" ] && mb_ledger_has_version "$l" "$vn" && return 0; done
  return 1
}

# ── 派生本轮身份（**纯函数：只算不写盘**）───────────────────────────────────────
# 写台账只发生在"真的开编那一刻"（mb_ledger_record，调用方负责）；**复用那一轮一个字都不写**。
# 出参：MB_VERSION_NAME / MB_VERSION_CODE / MB_ID_SOURCE(reuse|mint|forced) / MB_ID_BASELINE / MB_ID_DIRTY / MB_ID_GIT / MB_ID_REASON
mb_derive_identity() {  # <ledger> <git> <dirty 0|1> <lineId> [--force-revision <原因>] [额外只读账本…]
  local ledger="$1" git="$2" dirty="${3:-0}" line="${4:-agent}"; shift 4 || true
  local force=""
  if [ "${1:-}" = "--force-revision" ]; then force="${2:-未给原因}"; shift 2; fi
  local -a extra=("$@")
  local vn reused code baseline fp="${MB_FP_FOR_IDENTITY:-}"
  vn="$(mb_identity_of "$git" "$dirty" "$line" "${fp:-}")" || return 1
  baseline="$(mb_ledger_max_code "$ledger" ${extra[@]+"${extra[@]}"})"
  reused="$(mb_ledger_code_of_identity "$vn" "$ledger" ${extra[@]+"${extra[@]}"})" || reused=""
  if [ -n "$force" ]; then
    code=$(( baseline + 1 )); MB_ID_SOURCE="forced"        # 显式重出一版，原因进台账
  elif [ -n "$reused" ]; then
    code="$reused"; MB_ID_SOURCE="reuse"                   # ← V1 的核心：号从**台账**来，不从时钟来
  else
    code=$(( baseline + 1 )); MB_ID_SOURCE="mint"
  fi
  printf '%s' "$code" | grep -qE '^[0-9]+$' || { echo "✗ 派生出的 versionCode 不是整数：'$code'" >&2; return 1; }
  [ "$code" -le "$MB_VERSION_CODE_MAX" ] || {
    echo "✗ versionCode=$code 超过上界 $MB_VERSION_CODE_MAX（Android 2^31-1）" >&2; return 1; }
  if [ "$MB_ID_SOURCE" != "reuse" ]; then
    [ "$code" -gt "$baseline" ] || {
      echo "✗ versionCode=$code 没有严格大于历史最大值 $baseline —— 倒退就是今天中午那个坑（同版本 -r 被静默跳过）" >&2; return 1; }
    mb_ledger_code_taken_by_other "$code" "$vn" "$ledger" ${extra[@]+"${extra[@]}"} && {
      echo "✗ 台账被玩坏：$code 已被别的身份占用（见上面那行）" >&2; return 1; }
  fi
  MB_VERSION_NAME="$vn"; MB_VERSION_CODE="$code"; MB_ID_BASELINE="$baseline"
  MB_ID_DIRTY="$dirty"; MB_ID_GIT="$git"; MB_ID_REASON="${force:-}"
  MB_BUILD_ID="$vn"; export MB_BUILD_ID     # 老调用点仍读 MB_BUILD_ID：保留别名，但绝不制造第二个真源
  return 0
}

# 能力清单的**规范形**（喂进构建输入指纹之前必须把随时间/工作区漂移的三项摘掉：
# generatedAt / gitHead / sources —— 与 scripts/verify_capability_manifest.mjs 的 stripVolatile 同一口径，
# 两处不同口径就会出现"机检说清单一样、指纹说输入变了"那种自相矛盾）。
mb_capability_canonical() {
  local raw; raw="$(mb_capability_emit 2>/dev/null)" || return 1
  [ -n "$raw" ] || return 1
  if command -v python3 >/dev/null 2>&1; then
    printf '%s' "$raw" | python3 -c '
import json, sys
d = json.load(sys.stdin)
for k in ("generatedAt", "gitHead", "sources"): d.pop(k, None)
sys.stdout.write(json.dumps(d, ensure_ascii=False, sort_keys=True, separators=(",", ":")))
' || return 1
  else
    printf '%s' "$raw" | "${MB_NODE:-node}" -e '
let b = ""; process.stdin.on("data", (c) => (b += c)).on("end", () => {
  const d = JSON.parse(b);
  for (const k of ["generatedAt", "gitHead", "sources"]) delete d[k];
  const rec = (v) => Array.isArray(v) ? v.map(rec)
    : (v && typeof v === "object" ? Object.fromEntries(Object.keys(v).sort().map((k) => [k, rec(v[k])])) : v);
  process.stdout.write(JSON.stringify(rec(d)));
});' || return 1
  fi
  return 0
}

# ── 构建输入指纹：「输入未变 ⇒ 不重编、不 mint」的那把尺子 ──────────────────────
# 覆盖**真正进包体的东西**，一份都不许漏：
#   · Dart 全部源文件（lib/**）—— capability 那套（Dart 侧 tier 注册表 / 工具常量与 builder /
#     kBuiltinSkills / refreshSkills 调用点）本身就写在 Dart 里，被整体哈希覆盖；同时**再**把
#     `verify_capability_manifest.mjs --emit` 那份清单原文喂进哈希（双保险：清单自己变了也算输入变了）；
#   · 资源与清单：assets/**、pubspec.yaml/lock、analysis_options.yaml；
#   · 原生侧：android/** 的 gradle 脚本与 src/main（身份注入、build_info 通道、AndroidManifest 都在那儿）；
#   · 编译期注入：MB_BASE_URL / MB_APP_ID / MB_APP_ID_SUFFIX / MB_LINE_ID / 额外 flutter build 参数 —— 改一个字包体就不同。
# 只按「路径 + 内容」算，不看 mtime / inode ⇒ 同一份内容重复算必然得到同一个值；这才配当"内容的函数"的尺子。
# 算不出来一律**非零**：宁可不复用、重新编，也不许在没指纹的情况下冒充"输入未变"把旧产物端出去。
mb_build_input_fingerprint() {   # → stdout 64 位十六进制；算不出来 ⇒ 非零
  local root="${MB_PROJECT_ROOT:?MB_PROJECT_ROOT 没设，算不了构建输入指纹}"
  local -a dirs=("$root/src/app/lib" "$root/src/app/assets" "$root/src/app/android")
  local -a files=("$root/src/app/pubspec.yaml" "$root/src/app/pubspec.lock" "$root/src/app/analysis_options.yaml")
  local f cap
  # 能力清单先算（它是"输入没变"判据的一部分，也是 fail-fast 的点）—— **在管道之前**算，
  # 否则失败时 return 发生在子 shell 里，函数返回不了非零（函数体整体挂管道 = 定义即执行，别再犯）。
  cap="$(mb_capability_canonical 2>/dev/null)" || {
    echo "✗ 算不出能力清单 ⇒ 构建输入指纹不完整：这一轮按「必须重编」处理，不许复用旧产物" >&2; return 1; }
  {
    for f in "${dirs[@]}"; do
      [ -d "$f" ] || continue
      # ── 排的是**构建区**，不是任何进包内容 ────────────────────────────────────
      #   build/ .gradle/ .dart_tool/ .cxx/ .externalNativeBuild/ .kotlin/ 都是工具自己写的目录。
      #   其中 .cxx 是 2026-12-02 补的：里面 66 个文件全是 CMake/NDK 主机侧构建系统文件（CMakeCache、CompilerId、
      #     *.o、ninja 日志、configure_fingerprint.bin），**configure_fingerprint.bin 每次 configure 都被重写**，
      #     没排它 ⇒ 同一份内容连跑两次指纹从 3e8ee458… 跳到 ba524134… ⇒「输入未变」永远判否 ⇒ V1 复用那条腿废掉，
      #     而它废掉的代价正是"每次重跑发一个新版本号"（本条要根治的病）。它进不进包体？列 APK 583 条实测：
      #     `cxx` 只命中 lib/arm64-v8a/libsherpa-onnx-cxx-api.so（一个 .so 名字里带 cxx），
      #     configure_fingerprint / CMakeCache / ninja 均 **0 条**；仓内 CMakeLists.txt 与 .cpp 各 0 个，
      #     那些 .so 全来自 pub 包 sherpa_onnx（由 pubspec.lock 钉死，lock 在集内）⇒ 排构建区没排掉任何内容。
      #   GeneratedPluginRegistrant.java **留在集内**：由 pubspec.lock 决定、内容确定，插件注册表真进包体。
      #   二进制只排 **gradle-wrapper.jar 这一个文件名**（工具二进制，不进包体）。过去这里排的是
      #     ! -name '*.so' ! -name '*.aar' ! -name '*.jar' 一整**类别** —— 今天集内恰好只有 wrapper 一个命中所以没漏，
      #     但哪天有人往 android/app/libs/ 丢一颗 .jar 或 jniLibs/*.so（那是真进包体的内容），旧写法就会把它静默
      #     当成"不是输入" ⇒ 那才是"为了让复用腿绿而缩小指纹"。所以按文件名点杀，不按类别。
      find "$f" -type f \
        ! -path '*/build/*' ! -path '*/.gradle/*' ! -path '*/.dart_tool/*' \
        ! -path '*/.cxx/*' ! -path '*/.externalNativeBuild/*' ! -path '*/.kotlin/*' \
        ! -name 'local.properties' ! -name 'gradle-wrapper.jar' \
        -print0 2>/dev/null
    done
    for f in "${files[@]}"; do [ -f "$f" ] && printf '%s\0' "$f"; done
    true
  } | sort -z | xargs -0 -r sha256sum 2>/dev/null
  printf 'dart-define MB_BASE_URL=%s\n' "${MB_BASE_URL:-}"
  printf 'dart-define MB_APP_ID=%s\n' "${MB_APP_ID:-}"
  printf 'dart-define MB_APP_ID_SUFFIX=%s\n' "${MB_APP_ID_SUFFIX:-}"
  printf 'mb lineId=%s apkBasename=%s\n' "${MB_LINE_ID-agent}" "${MB_APK_BASENAME-app-debug.apk}"
  printf 'flutter-args %s\n' "${MB_FLUTTER_ARGS_FOR_FINGERPRINT:-}"
  printf 'capability %s\n' "$cap"
  return 0
}
# 上面那个函数体的输出经 this wrapper 收成一行 sha256（管道放在**调用处**，不进函数定义的括号里）
mb_build_input_fingerprint_hex() { mb_build_input_fingerprint | sha256sum | awk '{print $1}'; }

# ── V4：dirty 就是脏，脏包不许上老板点名的机器 ──────────────────────────────────
# 两条判据**任一**命中就拒装：① 本轮工作区 gitDirty≠0；② 要装的这颗身份里带 -dirty。
# 逃生口 MB_ALLOW_DIRTY=1 必须"申报"（日志里明写这是脏包、脏在哪、凭什么放行），不许静默放行。
# 今天那次 gitDirty=7 是另一条线的 src/server/** 在制品把树弄脏的 —— 正说明这条必须有。
# ── V4 的"脏的是谁"分辨（唯一真源；`agent_build.sh` 的两个装包入口与 node 自测都调这一份）────────
# 返回 0 = **要装的这颗包本身不脏**，V4 不该拦它；返回 1 = 交给 mb_assert_install_allowed 照旧判。
#   ① 要装的这颗的身份**不带 -dirty**，且逐字等于"当前 HEAD 该有的干净身份" `<gitShort>·<lineId>`；
#      HEAD 一动，`<gitShort>` 就对不上 ⇒ 豁免当场作废（拿旧包冒充新 HEAD 是另一码事，那一步由 sha/台账拦）；
#   ② 它的 sidecar.buildInputFingerprint 与调用方本轮现算的指纹**逐字相等** ⇒ 工作区脏掉的那些文件一个都没进包；
#   ③ 任一不成立（改了 lib/assets/android、pubspec、analysis_options、dart-defines、能力清单）⇒ 不豁免。
# 为什么要有这一条（2026-12-02 实测）：包是干净树编的（身份 `4f350d2·agent`），随后只改了一个**脚本**文件，
# 工作区变脏 ⇒ 老判据把这颗与 HEAD 逐字相同的干净包也拦在机外；而人为了装机去用 MB_ALLOW_DIRTY=1，
# 就得到一条**说谎的【申报】**（屏幕上不带 -dirty，日志却说"装的是脏包"）。判据得钉在**要装的那颗包**上。
# 这不是逃生口：MB_ALLOW_DIRTY 原样留着（那条才是"我知道是脏包还要装"，照旧打【申报】）。
# ── 设备侧基址与连通性（**只读**；2026-12-02 老板在验收机上看到红横幅，我们却拿"本机 curl 200"当证据）──
# 死规矩：**判连通只能站在设备上打**。本机 127.0.0.1 通、开发机能打 200，都不代表那台手机连得上
# ——今天就是这么被自己骗过去的（我在开发机上 curl /healthz 拿到 200，K90 屏幕上还挂着红横幅）。
# 所以这三个函数全程走传进来的 adb 可执行（机检把它指到 scripts/mb_stub_adb.sh 上跑，真机一字节不碰）。
mb_packaged_default_base_url() {  # <config.dart 路径> → stdout 打包默认基址（dart-define 的 defaultValue）
  local f="${1:-}"
  [ -r "$f" ] || return 1
  sed -n "s/.*defaultValue:[[:space:]]*'[^']*'/&/p" "$f" | sed -n "s/.*'\\([^']*\\)'.*/\\1/p" | grep -E '^https?://' | head -1
}

mb_device_base_url() {  # <adb 可执行> <目标> <包名> <config.dart 路径> → stdout "<基址>|<来源>"；读不出返回 1
  local adb_bin="$1" target="$2" pkg="$3" cfg="${4:-}"
  local k="flutter.cfg_base_url" xml="" got="" dflt=""
  xml="$("$adb_bin" -s "$target" shell "run-as $pkg cat shared_prefs/FlutterSharedPreferences.xml" 2>/dev/null < /dev/null | tr -d '\r')" || xml=""
  # 两段式剥值，不用一条贪婪 sed：贪婪 \(.*\)</string> 实测会把尾巴 </map> 一起吞进来（第一次跑就中招）
  got="$(printf '%s' "$xml" | sed -n "s|.*name=\"$k\"[^>]*>||p" | head -1 | sed 's|</string>.*||')"
  if [ -n "$got" ]; then printf '%s|设备内「服务器设置」存的（shared_prefs %s）\n' "$got" "$k"; return 0; fi
  dflt="$(mb_packaged_default_base_url "$cfg")" || dflt=""
  if [ -n "$dflt" ]; then printf '%s|打包默认（设备上没存过自定义基址）\n' "$dflt"; return 0; fi
  return 1
}

# 设备侧真打一次。返回：0=通；1=不通（打印**设备侧的失败原文**）；2=设备侧没有探测工具（=**没测**，不是通）。
# 只用设备上的 curl，其次 nc；**绝不在本机 curl 一下冒充设备侧** —— 那是今天犯过的错。
mb_device_http_probe() {  # <adb 可执行> <目标> <url> → 见上
  local adb_bin="$1" target="$2" url="$3" out="" code="" host="" port="" path=""
  printf '%s' "$url" | grep -qE '^https?://' || return 1
  # 基址是 **origin**（不带路径）时补上健康检查路径：服务端根路径没有路由，直接打 origin 会拿 404 ——
  # 今天第一次跑就被 404 骗了一次（差点把"服务端活着"判成"连不上"）。带路径的（如 /v1/app/config）照原样打。
  case "$url" in
    *://*/*) : ;;                       # 已经带路径，照原样
    *) url="${url%/}/healthz" ;;
  esac
  out="$("$adb_bin" -s "$target" shell "command -v curl || command -v nc" 2>/dev/null < /dev/null | tr -d '\r' | head -1)" || out=""
  if printf '%s' "$out" | grep -q 'curl'; then
    out="$("$adb_bin" -s "$target" shell "curl -sS -m 8 -o /dev/null -w 'http_code=%{http_code} time=%{time_total}' '$url' 2>&1" < /dev/null | tr -d '\r')"
    code="$(printf '%s' "$out" | sed -n 's/.*http_code=\([0-9]*\).*/\1/p')"
    if printf '%s' "$code" | grep -qE '^(2|3)[0-9][0-9]$'; then
      printf '设备侧实测 %s\n' "$out"; return 0
    fi
    printf '设备侧实测失败：%s\n' "${out:-（设备侧 curl 一个字节都没回）}"
    return 1
  fi
  if printf '%s' "$out" | grep -q 'nc'; then
    host="$(printf '%s' "$url" | sed -n 's|^https\?://\([^:/]*\).*|\1|p')"
    port="$(printf '%s' "$url" | sed -n 's|^https\?://[^:/]*:\([0-9]*\).*|\1|p')"; [ -n "$port" ] || port=80
    path="$(printf '%s' "$url" | sed -n 's|^https\?://[^/]*\(/.*\)$|\1|p')"; [ -n "$path" ] || path=/healthz
    out="$("$adb_bin" -s "$target" shell "printf 'GET ${path} HTTP/1.0\r\nHost: ${host}\r\n\r\n' | nc -w 3 ${host} ${port} | head -1" < /dev/null | tr -d '\r')"
    if printf '%s' "$out" | grep -qE 'HTTP/[0-9.]+ (2|3)[0-9][0-9]'; then
      printf '设备侧实测（nc）%s\n' "$out"; return 0
    fi
    printf '设备侧实测失败（nc）：%s\n' "${out:-（设备侧 nc 一个字节都没回）}"
    return 1
  fi
  printf '设备侧没有 curl 也没有 nc —— 连通性**没测**（不是通，是没测），不许拿本机 curl 顶这一格\n'
  return 2
}

mb_v4_artifact_is_clean() {  # <apk> <期望的干净身份> <本轮构建输入指纹> → 0=豁免
  local apk="${1:-}" want="${2:-}" fp="${3:-}" sc_vn sc_fp
  [ -n "$want" ] && [ -n "$fp" ] || return 1
  printf '%s' "$want" | grep -qE "$MB_ID_RE_CANON" || return 1   # 只认合法身份形状
  case "$want" in *-dirty*) return 1 ;; esac                       # 带 -dirty 的身份永不豁免
  [ -f "$apk" ] || return 1
  sc_vn="$(mb_sidecar_get "$(mb_sidecar_path "$apk")" versionName 2>/dev/null || true)"
  sc_fp="$(mb_sidecar_get "$(mb_sidecar_path "$apk")" buildInputFingerprint 2>/dev/null || true)"
  [ "$sc_vn" = "$want" ] || return 1
  [ "$sc_fp" = "$fp" ] || return 1
  return 0
}

mb_assert_install_allowed() {  # <versionName> [gitDirty 条数] → 0=放行；2=拒装（红字已打印）
  local vn="${1:-}" dirty="${2:-0}"
  printf '%s' "$dirty" | grep -qE '^[0-9]+$' || dirty=0
  local isdirty=0 why=""
  case "$vn" in
    *"-dirty${MB_ID_SEP}"*) isdirty=1; why="要装的这颗身份里带 -dirty（$vn）" ;;
  esac
  if [ "$dirty" != "0" ]; then
    isdirty=1; why="${why:+$why；}本轮工作区有 $dirty 个未提交改动（含未跟踪）"
  fi
  [ "$isdirty" = 0 ] && return 0
  if [ "${MB_ALLOW_DIRTY:-0}" = "1" ]; then
    printf '⚠ 【申报】本轮装的是**脏包**：%s\n' "$why" >&2
    printf '⚠ 放行凭据 MB_ALLOW_DIRTY=1（V4 的逃生口）。屏幕上那一格会照实念 -dirty —— 这是要的效果，不许把它抹掉。\n' >&2
    MB_DIRTY_DECLARED=1
    return 0
  fi
  printf '✗ V4 拒装：dirty 就是脏 —— %s\n' "$why" >&2
  printf '  脏包不许上老板点名的机器（今天那次 gitDirty=7 就是别人的在制品导致的 —— 装上去谁都不知道跑的到底是哪份代码）。\n' >&2
  printf '  要确实装这一颗：显式加 MB_ALLOW_DIRTY=1，并在交活汇报里申报（谁批的、脏在哪几个文件）。\n' >&2
  printf '  正路只有一条：把那 %s 个改动收进 HEAD（或撤销），让身份回到不带 -dirty 的那一颗。\n' "$dirty" >&2
  return 2
}

# ── 台账一行：M|versionName|git|sha256|tag|package|原因|输入指纹|审计时间 ────────────
# sha 先占位 '-'，出包后由 mb_ledger_seal 补一行带 sha 的。
# **第 9 列那个时间是审计**（什么时候登记的），第 1 列那个号从台账派生、与墙钟无关 —— 时间不进身份。
mb_ledger_record() {
  local ledger="$1" m="$2" vn="$3" git="$4" pkg="$5" tag="${6:-planned}" reason="${7:-}" fp="${8:-}"
  mkdir -p "$(dirname "$ledger")" 2>/dev/null || true
  printf '%s|%s|%s|-%s|%s|%s|%s|%s|%s\n' "$m" "$vn" "$git" "" "$tag" "$pkg" \
    "$(printf '%s' "$reason" | tr -d '|[:cntrl:]')" "${fp:-}" \
    "$(date '+%Y-%m-%dT%H:%M:%S%z')" >> "$ledger"
}
mb_ledger_seal() {  # 出包成功后把 sha256 落到 ledger（"这颗包确实编出来过"的旁证）
  local ledger="$1" m="$2" vn="$3" git="$4" sha="$5" pkg="$6" fp="${7:-}"
  printf '%s|%s|%s|%s|sealed|%s||%s|%s\n' "$m" "$vn" "$git" "$sha" "$pkg" \
    "${fp:-}" "$(date '+%Y-%m-%dT%H:%M:%S%z')" >> "$ledger"
}

# ── sidecar：产物的自我证明 ───────────────────────────────────────────────────
# sidecar 与 apk 同目录同名 + `.manifest.json`。**六项必备**：sha256 / versionName / package / mtime / gitHead
# ＋ **capability（能力清单，2026-12-01 加的第六项）**：它回答的是老板那句
# 「智能体、复刻的能力为什么经常打包还会丢」—— 前五项只能证明"这颗包是我编的、没被人换过"，
# 证不了"这颗包带了哪些能力"。能力清单由 `scripts/verify_capability_manifest.mjs --emit` 从**构建输入**算出来
# （档位 / 工具 / skills，一律不读 UI），写进 sidecar，装包侧与闸门再拿当下的构建输入对账。
# 装包侧按它核验 —— "文件名对不上内容"（今天真发生过）从此是机检项，不是靠人盯。
MB_SIDECAR_FIELDS="sha256 versionName versionCode package mtime gitHead capability builtAt epochMinute builder apk size lineId authoritativePath scratchPath identitySource identityBaseline buildInputFingerprint reused mintedAt"

mb_sidecar_path() { echo "$1.manifest.json"; }

# 写 sidecar。**不用不带引号的 heredoc**：老版本是 `cat <<EOF` 里塞 `"argv": "$MB_SC_ARGS"`，
# 于是 argv 里出现 `$(…)` / 反引号就会被 shell **当命令执行**（老板今天点过的那条：有 agent 把示例命令
# 不带引号写进 heredoc，结果真跑了 `pm clear`）。改成 printf 逐行拼，值一律过 mb_json，模板里没有任何展开。
mb_write_sidecar() {
  local apk="$1"
  local sc; sc="$(mb_sidecar_path "$apk")"
  local size mt mti vc cap
  size="$(stat -c %s "$apk" 2>/dev/null || echo 0)"
  mt="$(mb_mtime "$apk")"
  mti="$(date -d "@$mt" '+%Y-%m-%dT%H:%M:%S%z' 2>/dev/null || echo unknown)"
  vc="${MB_SC_VERSION_CODE:-0}"
  printf '%s' "$vc" | grep -qE '^[0-9]+$' || vc=0   # 不是纯数字（空/负号/带空格）一律写 0，别让 sidecar 变成非法 JSON
  # capability 必须是 node 吐出来的那一个 JSON 对象；不长得像对象就当没有（宁缺毋伪证）
  cap="${MB_SC_CAPABILITY_JSON:-}"
  case "$cap" in '{'*) ;; *) cap='null' ;; esac
  local -a L=()
  L+=("  \"schema\": \"$(mb_json "${MB_SC_SCHEMA:-musicbox.apk.manifest/v2}")\"")
  L+=("  \"apk\": \"$(mb_json "$apk")\"")
  L+=("  \"size\": $size")
  L+=("  \"sha256\": \"$(mb_json "${MB_SC_SHA:-}")\"")
  L+=("  \"package\": \"$(mb_json "${MB_SC_PACKAGE:-}")\"")
  L+=("  \"versionName\": \"$(mb_json "${MB_SC_VERSION_NAME:-}")\"")
  L+=("  \"versionCode\": $vc")
  L+=("  \"mtime\": $mt")
  L+=("  \"mtimeIso\": \"$(mb_json "$mti")\"")
  L+=("  \"gitHead\": \"$(mb_json "${MB_SC_GIT_HEAD:-}")\"")
  [ -n "${MB_SC_DIRTY:-}" ]    && L+=("  \"gitDirty\": \"$(mb_json "$MB_SC_DIRTY")\"")
  [ -n "${MB_SC_ARGS:-}" ]     && L+=("  \"argv\": \"$(mb_json "$MB_SC_ARGS")\"")
  # epochMinute / builtAt / mintedAt 是**审计字段**（什么时候登记的），V1 之后**不再参与身份**：
  # 老脚本时代 versionCode 就等于 epochMinute，那份恒等式只对 2026-12-02 之前的产物有意义。
  L+=("  \"epochMinute\": ${MB_SC_EPOCH_MINUTE:-0}")
  L+=("  \"builtAt\": \"$(mb_json "${MB_SC_BUILT_AT:-}")\"")
  L+=("  \"mintedAt\": \"$(mb_json "${MB_SC_MINTED_AT:-}")\"")
  L+=("  \"builder\": \"$(mb_json "${MB_SC_BUILDER:-scripts/agent_build.sh}")\"")
  L+=("  \"appIdSuffix\": \"$(mb_json "${MB_SC_SUFFIX:-}")\"")
  # ── V1 的自证三项：号从哪儿来、输入是哪一份、为什么重出（不重编的判据也在这儿）──
  L+=("  \"identitySource\": \"$(mb_json "${MB_SC_ID_SOURCE:-unknown}")\"")        # reuse|mint|forced（从台账算出来的，不是猜的）
  L+=("  \"identityBaseline\": ${MB_SC_ID_BASELINE:-0}")                          # mint 那一刻台账里的历史最大号
  [ -n "${MB_SC_ID_REASON:-}" ] && L+=("  \"revisionReason\": \"$(mb_json "$MB_SC_ID_REASON")\"")
  L+=("  \"buildInputFingerprint\": \"$(mb_json "${MB_SC_INPUT_FINGERPRINT:-}")\"")
  L+=("  \"reused\": $([ "${MB_SC_REUSED:-0}" = "1" ] && echo true || echo false)")
  # 下面三项是"这条线一个权威产物目录"的机检依据：一颗包在 sidecar 里自报它**应该**躺在哪儿，
  # 校验侧就能认出"躺在共用 scratch 上的那颗不是它"（今天的装错包形状）。
  L+=("  \"lineId\": \"$(mb_json "${MB_SC_LINE_ID:-${MB_LINE_ID-agent}}")\"")
  L+=("  \"authoritativePath\": \"$(mb_json "${MB_SC_AUTH_PATH:-$apk}")\"")
  L+=("  \"scratchPath\": \"$(mb_json "${MB_SC_SCRATCH_PATH:-}")\"")
  L+=("  \"capability\": $cap")
  L+=("  \"capabilitySource\": \"$(mb_json "${MB_SC_CAPABILITY_SOURCE:-scripts/verify_capability_manifest.mjs --emit（从构建输入算，不读 UI）}")\"")
  L+=("  \"identityRule\": \"V1（2026-12-02 起）+ V1 补（同日二稿）：versionName=<gitShort7>[-dirty[+<构建输入指纹前6位>]]·<lineId> —— 脏构建并上指纹，内容变了身份就变（同内容重跑仍复用号）；versionCode=台账派生的确定性整数（同一 (commit,dirty,指纹,line) 复用台账里的号，新的才取历史最大+1）。身份里没有时钟。epochMinute/builtAt/mintedAt 只是审计。旧产物（<git>-<12 位分钟戳>、无 +fp6 的 -dirty 形状）仍按老形状认，但不再派生。\"")
  local body="" line
  for line in "${L[@]}"; do
    [ -n "$body" ] && body+=$',\n'
    body+="$line"
  done
  printf '{\n%s\n}\n' "$body" > "$sc" || return 1
  echo "$sc"
}

mb_json() {  # 最小 JSON 字符串转义（反斜杠/双引号/控制符）
  printf '%s' "${1:-}" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\t/\\t/g' | tr -d '\r\n'
}

# 读 sidecar 字段（无 jq 依赖：python3 在则用 python3 严格解析，退化成 sed 抠）
mb_sidecar_get() {  # <sidecar> <key> → stdout
  local sc="$1" key="$2"
  [ -f "$sc" ] || return 1
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$sc" "$key" <<'PY'
import json,sys
try:
    d=json.load(open(sys.argv[1],encoding='utf-8'))
except Exception:
    sys.exit(1)
k=sys.argv[2]
if k not in d: sys.exit(1)
v=d[k]
sys.stdout.write('' if v is None else (str(v).lower() if isinstance(v,bool) else str(v)))
PY
  else
    sed -n "s/.*\"$key\"[[:space:]]*:[[:space:]]*\"\{0,1\}\([^\",}]*\)\"\{0,1\}.*/\1/p" "$sc" | head -1
  fi
}

# ── 能力自证（2026-12-01）：sidecar 里必须带 capability 块，且与构建输入算出的清单一致 ──
# 为什么归到归属判定里：老板要的是"这颗包到底带没带这些能力"在**打包那一刻**就机检得出来。
# 一颗没有 capability 块的包，就算 sha / 包名 / versionName 全对，也只证明了"是我编的"，
# 没证明"带了什么"—— 而 15:02 与"旧 40 分钟那颗"两次事故共同说明：**看着像自己人、内容却是旧的**，
# 只靠身份项是拦不住的。判 foreign 的后果是移进 quarantine（永不 rm），不是删。
mb_sidecar_has_field() {  # <sidecar> <key> → 0/1
  local sc="$1" key="$2"
  [ -f "$sc" ] || return 1
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$sc" "$key" <<'PY'
import json,sys
try:
    d=json.load(open(sys.argv[1],encoding='utf-8'))
except Exception:
    sys.exit(1)
v=d.get(sys.argv[2])
sys.exit(0 if isinstance(v,dict) and v else 1)
PY
  else
    grep -q "\"$key\"[[:space:]]*:[[:space:]]*{" "$sc"
  fi
}

# 出一份"构建输入侧"的能力清单 JSON（无 node 就返回 1，由调用方决定是硬失败还是放行）。
mb_capability_emit() {
  local node="${MB_NODE:-node}"
  command -v "$node" >/dev/null 2>&1 || return 1
  local script="${MB_CAPABILITY_SCRIPT:-${MB_PROJECT_ROOT:-$PWD}/scripts/verify_capability_manifest.mjs}"
  [ -f "$script" ] || { echo "✗ 找不到能力清单脚本 $script" >&2; return 1; }
  "$node" "$script" --emit
}

# 机检一份产物：清单缺档位 / 缺必需工具 / skills 注入为 0 / 身份不合规 → 非零。
mb_capability_verify() {  # <apk> <期望包名> [sidecar] [ledger]
  local node="${MB_NODE:-node}" script="${MB_CAPABILITY_SCRIPT:-${MB_PROJECT_ROOT:-$PWD}/scripts/verify_capability_manifest.mjs}"
  local apk="$1" line="$2" sc="${3:-}" ledger="${4:-}"
  if [ "${MB_NO_CAPABILITY_VERIFY:-0}" = "1" ]; then
    echo "! 已按 MB_NO_CAPABILITY_VERIFY=1 **跳过**能力清单机检 —— 这一轮是【未验】，不是通过。只留给排障用。" >&2
    return 0
  fi
  command -v "$node" >/dev/null 2>&1 || { echo "⚠ 没有 node，能力清单机检跑不了（这条不能当通过：只是没查）" >&2; return 127; }
  [ -f "$script" ] || { echo "✗ 找不到能力清单脚本 $script" >&2; return 2; }
  local args=("$script" "--apk" "$apk" "--line" "$line")
  [ -n "$sc" ] && args+=(--sidecar "$sc")
  [ -n "$ledger" ] && args+=(--ledger "$ledger")
  "$node" "${args[@]}"
}

# ── 归属判定：这个 apk 到底是不是"我们这条线刚编出来的那一颗" ──────────────────
# 出参 MB_OWN_*；返回 0=ours，1=foreign（含"看着像我们的但没人作证"），2=读不出（坏包）
# 判 ours 的**三个条件必须同时成立**，缺一个都算陌生产物：
#   ① aapt 读出的 package == 期望包名（这条线固定 com.musicbox.musicbox.agent）
#   ② aapt 读出的 versionName 合身份形状（别人手工塞的包名对但身份串是手写的，照样露馅）
#   ③ 它旁边的 sidecar 在、且 sidecar.sha256 == 实际 sha256、且 sidecar 的五项与 aapt 实况一致
#      —— 这一条专治"文件名对得上、内容被人换过"。
mb_classify() {
  local apk="$1" expect_pkg="$2" ledger="${3:-}"
  local -a extra=()
  if [ "$#" -gt 3 ]; then shift 3; extra=("$@"); fi
  MB_OWN_VERDICT=""; MB_OWN_REASON=""; MB_OWN_PACKAGE=""; MB_OWN_VERSION_NAME=""; MB_OWN_VERSION_CODE=""
  MB_OWN_SHA=""; MB_OWN_MTIME=""; MB_OWN_MTIME_ISO=""; MB_OWN_SIDECAR=""; MB_OWN_PATH_DRIFT=""
  if [ ! -f "$apk" ]; then MB_OWN_VERDICT="absent"; MB_OWN_REASON="路径上没有文件"; return 2; fi
  MB_OWN_SHA="$(mb_sha256 "$apk")"; MB_OWN_MTIME="$(mb_mtime "$apk")"
  MB_OWN_SIDECAR="$(mb_sidecar_path "$apk")"
  MB_OWN_MTIME_ISO="$(date -d "@$MB_OWN_MTIME" '+%Y-%m-%dT%H:%M:%S%z' 2>/dev/null || echo unknown)"
  if ! mb_badging "$apk"; then
    MB_OWN_VERDICT="unreadable"
    MB_OWN_REASON="aapt dump badging 读不出 package（不是 apk / 坏包 / 缺 aapt）—— 按陌生处理，只移不删"
    return 2
  fi
  MB_OWN_PACKAGE="$MB_BADGE_PACKAGE"; MB_OWN_VERSION_NAME="$MB_BADGE_VERSION_NAME"; MB_OWN_VERSION_CODE="$MB_BADGE_VERSION_CODE"
  if [ "$MB_OWN_PACKAGE" != "$expect_pkg" ]; then
    MB_OWN_VERDICT="foreign"; MB_OWN_REASON="包名是 $MB_OWN_PACKAGE，不是本线固定的 $expect_pkg —— 别人的产物"
    return 1
  fi
  if ! printf '%s' "$MB_OWN_VERSION_NAME" | grep -qE "$MB_ID_RE"; then
    MB_OWN_VERDICT="foreign"
    MB_OWN_REASON="包名相同但 versionName=$MB_OWN_VERSION_NAME 不是构建身份形状（$MB_ID_RE）—— 不是本脚本编的"
    return 1
  fi
  local sc sc_sha sc_vn sc_pkg sc_vc
  sc="$MB_OWN_SIDECAR"
  if [ ! -f "$sc" ]; then
    MB_OWN_VERDICT="foreign"; MB_OWN_REASON="包名与身份串都像我们的，但旁边没有 sidecar 作证（$sc）—— 无法证明是本轮产物，按陌生处理"
    return 1
  fi
  sc_sha="$(mb_sidecar_get "$sc" sha256 || true)"; sc_vn="$(mb_sidecar_get "$sc" versionName || true)"
  sc_pkg="$(mb_sidecar_get "$sc" package || true)"; sc_vc="$(mb_sidecar_get "$sc" versionCode || true)"
  if [ -z "$sc_sha" ] || [ "$sc_sha" != "$MB_OWN_SHA" ]; then
    MB_OWN_VERDICT="foreign"
    MB_OWN_REASON="sidecar 说的是 sha256=${sc_sha:0:12}…，包体实测 sha256=${MB_OWN_SHA:0:12}… —— **内容被换过/不是作证的那一颗**（今天的事故形状），按陌生处理"
    return 1
  fi
  if [ "$sc_vn" != "$MB_OWN_VERSION_NAME" ] || [ "$sc_pkg" != "$MB_OWN_PACKAGE" ] || [ "$sc_vc" != "${MB_OWN_VERSION_CODE:-}" ]; then
    MB_OWN_VERDICT="foreign"
    MB_OWN_REASON="sidecar(vn=$sc_vn pkg=$sc_pkg vc=$sc_vc) 与 aapt 实况(vn=$MB_OWN_VERSION_NAME pkg=$MB_OWN_PACKAGE vc=$MB_OWN_VERSION_CODE) 不一致"
    return 1
  fi
  if [ -n "$ledger" ] && ! mb_ledger_has_version_any "$MB_OWN_VERSION_NAME" "$ledger" ${extra[@]+"${extra[@]}"}; then
    MB_OWN_VERDICT="foreign"
    MB_OWN_REASON="sha/sidecar 自洽，但 ledger（$ledger${extra[*]+ + ${extra[*]}}）里没有这次构建的记录 —— 来路不明的同款包，按陌生处理"
    return 1
  fi
  # ④ 能力自证块（2026-12-01）：没有 capability 块的产物，前五项全对也只证明"是我编的"，
  #    没证明"带了智能体 / 复刻 / 那几把工具 / 几条技能"。裸 `flutter build` 绕过入口的产物就死在这条上。
  if [ "${MB_ALLOW_NO_CAPABILITY:-0}" != "1" ] && ! mb_sidecar_has_field "$sc" capability; then
    MB_OWN_VERDICT="foreign"
    MB_OWN_REASON="包体、sidecar、ledger 三方都对，但 sidecar 里**没有 capability 块** —— 能力无从自证（裸 flutter build 或 capability 项落地之前的旧产物）。移开留证，重新走唯一入口出包；确认知道自己在干什么才用 MB_ALLOW_NO_CAPABILITY=1"
    return 1
  fi
  # ⑤ 位置自证（2026-12-01「一条线一个权威产物目录」）：sidecar 自己写了"我应该躺在哪儿"，
  #    现场这颗却躺在别处 ⇒ 记为**漂移**。这里只登记不改判（排障时还要拿它取证，判死反而查不下去），
  #    红不红由装包侧 / --check 决定 —— "同一颗 app-debug.apk 在两次拷贝之间被另一条线重编"就是这种形状。
  local authpath here
  authpath="$(mb_sidecar_get "$sc" authoritativePath || true)"
  if [ -n "$authpath" ]; then
    here="$(cd "$(dirname "$apk")" 2>/dev/null && pwd)/$(basename "$apk")"
    [ "$here" != "$authpath" ] && MB_OWN_PATH_DRIFT="sidecar 自证的权威位置是 $authpath，现场却在 $here —— 这不是那条线的权威产物（共用 scratch 上的一律先当别人的）"
  fi
  MB_OWN_VERDICT="ours"
  MB_OWN_REASON="package/versionName 实况 == sidecar == ledger，且 sidecar 带能力自证块 —— 五方一致"
  if [ "${MB_ALLOW_NO_CAPABILITY:-0}" = "1" ] && ! mb_sidecar_has_field "$sc" capability; then
    MB_OWN_REASON="package/versionName 实况 == sidecar == ledger，但 capability 块被 MB_ALLOW_NO_CAPABILITY=1 放行掉了 —— 这一颗的能力**没验过**（是「没查」，不是「查过是绿的」），装上去之前自己心里要有数"
  fi
  return 0
}

# ── legacy 助手：只服务 2026-12-02 之前那批 `<git>-<12 位分钟戳>` 产物（认旧物，不派新号）────
mb_stamp_of_minute() {  # epoch 分钟 → Asia/Shanghai 的 yyyyMMddHHmm（只给审计字段用）
  local m="$1"
  TZ="$MB_TZ" date -d "@$(( m * 60 ))" +%Y%m%d%H%M 2>/dev/null || echo 000000000000
}
mb_minute_of_stamp() {  # 反向：yyyyMMddHHmm（Asia/Shanghai）→ epoch 分钟。只用于审计 legacy 行
  local s="$1"
  printf '%s' "$s" | grep -qE '^[0-9]{12}$' || return 1
  local d="${s:0:4}-${s:4:2}-${s:6:2} ${s:8:2}:${s:10:2}"
  local e; e="$(TZ="$MB_TZ" date -d "$d" +%s 2>/dev/null)" || return 1
  [ $(( e % 60 )) -eq 0 ] || return 1
  echo $(( e / 60 ))
}

# 审计台账：**内容派生时代**的单调性（V1 重写）—— 机检证据，不靠人眼盯 lastUpdateTime。
# 行格式：`M|versionName|git|sha256|tag|package|原因|输入指纹|审计时间`
# 一次构建 = 一个不同的 M（`planned` 预留那一刻 + `sealed` 出包成功补 sha ⇒ 同一个 M 的两行算**一次**）。
#   只有 planned 没有 sealed = 那次构建没出包（失败），照样占号不许回收（回收号就是重演"同版本被跳过"）。
# 现在咬死的是这四条（旧版那条"12 位戳必须解回 M"只对 legacy 行还成立，新身份里根本不许有戳）：
#   ① M 必须**严格递增**（登记顺序上），任何倒退/重号 = 红；
#   ② 每个 M 只能属于一个身份（同一个 M 登记两个 versionName = 有人在别处另算身份 = 红）；
#   ③ **同一个身份可以有第二个 M，但只许是被 --force-revision 抬出来的**（该 M 必须带原因），
#      否则就是"同一份内容被 mint 了两个号" —— 那正是今天一个 commit 连出三个号的形状 = 红；
#   ④ 身份形状：新行必须合 MB_ID_RE_CANON 且**不含 ≥8 位连续数字**（时间戳混进身份 = 红）；
#      legacy 行（`<git>-<12 位分钟戳>`）继续验"戳能解回自己的 M"，验不过 = 红。
# 返回 0=成立；1=发现倒退/重号/无因重出/身份里带时间戳
mb_ledger_audit() {
  local ledger="$1"
  if [ ! -f "$ledger" ]; then echo "· ledger 还没有（$ledger 不存在）—— 还没通过本脚本构建过"; return 0; fi
  local bad=0 rows=0 builds=0
  local -a M_LIST=()
  local -A M_VN=() M_GIT=() M_SHA=() M_SEALED=() M_REASON=() M_FP=() M_AT=() VN_SEEN=() VN_SHA=()
  local m vn git sha tag pkg reason fp at
  while IFS='|' read -r m vn git sha tag pkg reason fp at _rest; do
    case "$m" in (''|'#'*|*[!0-9]*) continue ;; esac
    rows=$(( rows + 1 ))
    if [ -n "${M_VN[$m]:-}" ] && [ "${M_VN[$m]}" != "$vn" ]; then
      echo "  ✗ 同一个号 $m 登记了两个身份（${M_VN[$m]} / $vn）—— 号与串不同源，一定是有人在别处另算了身份"; bad=1
    fi
    M_VN[$m]="$vn"; M_GIT[$m]="${git:-?}"
    M_SEALED[$m]="$([ "${tag:-}" = sealed ] && echo 1 || echo "${M_SEALED[$m]:-0}")"
    [ -n "${reason:-}" ] && M_REASON[$m]="$reason"
    [ -n "${fp:-}" ]     && M_FP[$m]="$fp"
    [ -n "${at:-}" ]     && M_AT[$m]="$at"
    if [ -n "${sha:-}" ] && [ "${sha:-}" != "-" ]; then
      # ── V1 补（lead 2026-12-02 拍板）：同一身份**绝不允许**登记两份不同字节 ──────────────
      # 必须在**读循环**里查：打印循环是按 M 去重的，同一 M 的两行只留最后那个 sha，两个不同 sha 根本碰不到头
      # —— 2026-12-02 实测：这段先前写在打印循环里，对着今天那本真实的账（29936680 下 a94b70ab 与 504ade4b
      # 两个 sha）判了绿，等于装了个不咬人的判据。判据装了就得当着真物验它咬。
      # 只对**新形状**（身份里带 +fp6）硬判：无 +fp6 的行是 V1 补之前那批，账本里那条不一致是历史遗留，
      # 已经由"把指纹并进身份"根治，不许拿它把今天的构建全堵死（历史要认，见 LEGACY 那条纪律）。
      case "$vn" in
        *+*)
          if [ -n "${VN_SHA[$vn]:-}" ] && [ "${VN_SHA[$vn]}" != "$sha" ]; then
            echo "  ✗ 身份 $vn 登记了**两份不同字节**（${VN_SHA[$vn]:0:12}… / ${sha:0:12}…）—— 同一身份两颗包，「我的」那一格完全同名，人工验收机拿到哪一颗没人知道（V1 补禁止：身份里的 +fp6 没跟着内容走）"; bad=1
          else
            VN_SHA[$vn]="$sha"
          fi ;;
      esac
      M_SHA[$m]="$sha"
    fi
    case " ${M_LIST[*]-} " in *" $m "*) ;; *) M_LIST+=("$m") ;; esac
  done < <(grep -v '^#' "$ledger" 2>/dev/null)
  local prev_m=-1 prev_vn="" m2 stamp kind
  printf '  %-9s %-26s %-9s %-7s %-8s %-13s %s\n' "号(M)" "versionName" "git" "出包" "来源" "sha256(前12)" "登记时间(审计)"
  for m in "${M_LIST[@]:-}"; do
    [ -n "$m" ] || continue
    builds=$(( builds + 1 ))
    vn="${M_VN[$m]}"
    if [ "$m" -le "$prev_m" ]; then
      echo "  ✗ 号 $m 没有严格大于上一轮 $prev_m —— versionCode 会倒退（今天中午的病：同版本 -r 被静默跳过，adb 却回 Success）"; bad=1
    fi
    # 身份里那个 `+fp6` 必须就是台账这行的构建输入指纹前 6 位（防止有人手改身份串冒充新内容）
    case "$vn" in
      *\+*)
        if [ -n "${M_FP[$m]:-}" ]; then
          # `+` 之后到 `·` 之前那 6 位才是身份里那个指纹：`${vn##*+}` 会连 `·agent` 一起吃进来，必须再切一刀
          # （2026-12-02 实测被自己判红过一次：拿 `57831f·agent` 去比 `57831f`）。
          idfp="${vn##*+}"; idfp="${idfp%%${MB_ID_SEP}*}"; idfp="${idfp:0:6}"
          [ "${M_FP[$m]:0:6}" = "$idfp" ] || {
            echo "  ✗ $vn 身份里的 +$idfp 与台账 buildInputFingerprint 前 6 位（${M_FP[$m]:0:6}）不等 —— 身份串里的指纹不是这台机算出来的那份"; bad=1; }
        fi ;;
    esac
    # 同一身份重复出现：只许是 --force-revision 抬的（该 M 必须带原因）
    if [ -n "${VN_SEEN[$vn]:-}" ]; then
      if [ -n "${M_REASON[$m]:-}" ]; then
        echo "  · 身份 $vn 的第二版：号 $m（原因：${M_REASON[$m]}）—— --force-revision 显式抬的，合规"
      else
        echo "  ✗ 身份 $vn 被登记了两个号（${VN_SEEN[$vn]} / $m）却没有 --force-revision 的原因 —— 同一份内容 mint 出两版，正是今天一个 commit 三个号的形状"; bad=1
      fi
    else
      VN_SEEN[$vn]="$m"
    fi
    # 身份形状（新行 vs legacy 行分开验）
    if printf '%s' "$vn" | grep -qE "$MB_ID_RE_CANON"; then
      kind="V1"
      if printf '%s' "$vn" | grep -qE '[0-9]{8,}'; then
        echo "  ✗ 身份 $vn 里带 ≥8 位连续数字 —— 时间戳混进身份了（V1 禁止）"; bad=1
      fi
      stamp="${vn%%${MB_ID_SEP}*}"; stamp="${stamp%-dirty*}"
      # （`%-dirty*` 而不是 `%-dirty`：V1 补之后脏身份是 `…-dirty+57831f`，只剥 `-dirty` 会把 `+57831f`
      #   当成 git 段留给下面比对 —— 2026-12-02 实测被自己的审计判红过一次「git 段是 3c47133-dirty+57831f」。）
      [ "${M_GIT[$m]-?}" = "$stamp" ] || { echo "  ✗ $vn 的 git 段是 $stamp，台账的 git 列却是 ${M_GIT[$m]-?} —— 两处不同源"; bad=1; }
    elif mb_is_legacy_identity "$vn"; then
      kind="legacy"
      stamp="${vn#*-}"
      if m2="$(mb_minute_of_stamp "$stamp")"; then
        [ "$m2" = "$m" ] || { echo "  ✗ $vn 的 12 位戳解出 M=$m2，与登记的 M=$m 不符"; bad=1; }
      else
        echo "  ✗ $vn 的 12 位戳解不出时刻（legacy 行应为 yyyyMMddHHmm，Asia/Shanghai）"; bad=1
      fi
    else
      kind="?"
      echo "  ✗ $vn 既不合新身份形状（$MB_ID_RE_CANON）也不合 legacy 形状 —— 台账里混进了不是本入口派生的身份"; bad=1
    fi
    printf '  %-9s %-28s %-9s %-7s %-8s %-13s %s\n' "$m" "$vn" "${M_GIT[$m]-?}" \
      "$([ "${M_SEALED[$m]:-0}" = 1 ] && echo "已出包" || echo "未出包")" \
      "$([ -n "${M_REASON[$m]:-}" ] && echo "强抬" || echo "$kind")" \
      "${M_SHA[$m]-}…" "${M_AT[$m]-（老行无审计时间）}"
    # 强抬必须把**原因原文**念出来：谁抬的号、为什么抬，事后从 history 一眼查得到（不许只留一个"强抬"字）
    if [ -n "${M_REASON[$m]:-}" ]; then
      echo "            └ 强抬原因（原文）：${M_REASON[$m]}"
      [ -n "${M_FP[$m]:-}" ] && echo "            └ 该轮构建输入指纹：${M_FP[$m]}"
    fi
    prev_m="$m"; prev_vn="$vn"
  done
  echo "  （$rows 行 / $builds 次构建。V1 语义：**号是台账的函数不是墙钟的函数** —— 同一身份重复构建不落新行，"
  echo "    所以这里出现两个同号的身份就必须是 --force-revision；号必须严格大于它之前的每一个号。）"
  return "$bad"
}

# ── V3：前台用户可用性（2026-12-02 K90 实物逼出来的那一条）───────────────────────
# 一句话：**adb 回 Success 不算装上，versionName/versionCode/lastUpdateTime 三项全绿也不算装上** ——
# 真机实测（2026-12-02 18:31，`adb -s 100.75.247.55:5555`，serial 43328e37，Android 17）：
#     User 0:  … installed=false … stopped=true notLaunched=true …     ← 而前台就是这个 User 0
#     User 10: … installed=true  … notLaunched=true …
#     pm path com.musicbox.musicbox.agent  → **空**（前台用户没有这份代码路径）
# 而老回读的 `device_grep()` 只喂 `versionName=|versionCode=|lastUpdateTime=`，**`User 0:`/`User 10:`
# 从未进过 pattern、也从未进过任何变量** ⇒ 三项全绿而前台 installed=false 时**必然回绿** ——
# 这是结构性的，不是运气（正文见 CONTRACTS.md「版本=内容的函数」条目里钉的那句）。
#
# 本节的定位：**唯一一份解析，两处共用** ——
#   ① `scripts/agent_build.sh --install` 的回读五件套（真闸门）；
#   ② `node scripts/verify_capability_manifest.mjs --self-test` 的 per-user 档（execFileSync 调这里）。
# 判词只此一处。两处各写一份就会回到"构建侧说绿、自测侧说绿、设备上是红的"那种三方各说各话。
#
# **实物禁令**（本条与 V1/V2 同级）：`tmp/evidence/<机>-<身份>/dumpsys-peruser.txt` 不存在 ⇒
#   那条判词**不许存在**，`--self-test` 里那两档也不许存在，并且必须明打明写
#   「per-user 判档：未做（缺 dumpsys-peruser.txt 实物）」—— 不许静默 rc=0 让下一轮读成"过了"。
#   自测喂的是**这份实物**，不是照着记忆敲的字面串。
#
# 解析必须同时吃两种形状（K40 是 Android 13、K90 是 17，只吃一种必在另一台假绿）：
#   单行式（K90 实物）：`    User 0: ceDataInode=-1 … installed=false … notLaunched=true …`
#   块状式（13+ 的写法）：`    User 0:` 换行后缩进行里逐条 `installed=true` / `notLaunched=false`
# 坑（**实物里就有**，不许当没看见）：`Queries:` → `queryable via interaction:` 段里同样印着 `User 0:`，
#   那一种**不带** installed= ⇒ "看得见这个 user"必须是"认得出 installed=/notLaunched= 字段"，
#   否则就是拿一个无关段落里的 User 块当设备状态，那是另一种形状的假绿。

# 解析一份 dumpsys 原文里某个用户的安装态。出参一律 key=value，bash 与 node 都能吃。
mb_peruser_parse() {  # <dumpsys 文件|'-'> <用户号>
  local src="$1" want="$2"
  [ -n "$want" ] || { echo "✗ mb_peruser_parse 要带用户号" >&2; return 2; }
  printf '%s' "$want" | grep -qE '^[0-9]+$' || { echo "✗ 用户号必须是整数：'$want'" >&2; return 2; }
  local in
  if [ "$src" = "-" ]; then in="-"; else
    [ -f "$src" ] || { echo "✗ 没有这份 dumpsys：$src" >&2; return 2; }
    in="$src"
  fi
  awk -v want="$want" '
    function val(line, key,   s) {                 # 取 key=<到下一个空格>
      if (match(line, key "=[^ \t]*")) { s = substr(line, RSTART, RLENGTH); sub(/^[^=]*=/, "", s); return s }
      return "missing"
    }
    function has(line, key) { return index(line, key "=") > 0 }
    {
      line = $0
      if (line ~ /^[ \t]*$/) next
      if (match(line, /[^ \t]/)) ind = RSTART - 1; else next
      if (line ~ /^[ \t]*User [0-9]+:/) {
        match(line, /User [0-9]+:/); tok = substr(line, RSTART, RLENGTH); gsub(/[^0-9]/, "", tok); cur = tok + 0
        seen[cur] = 1; users = users " " cur
        inblk = 1; bi = ind
        if (has(line, "installed"))   { inst[cur] = val(line, "installed");   fields[cur] = 1; shape[cur] = "single-line" }
        if (has(line, "notLaunched")) { nl[cur]   = val(line, "notLaunched"); fields[cur] = 1; shape[cur] = "single-line" }
        if (has(line, "stopped"))     { st[cur]   = val(line, "stopped") }
        next
      }
      if (inblk == 1 && cur != "") {
        if (ind <= bi) { inblk = 0; next }
        if (has(line, "installed"))   { inst[cur] = val(line, "installed");   fields[cur] = 1; shape[cur] = "block" }
        if (has(line, "notLaunched")) { nl[cur]   = val(line, "notLaunched"); fields[cur] = 1; shape[cur] = "block" }
        if (has(line, "stopped"))     { st[cur]   = val(line, "stopped") }
        if (has(line, "dataDir"))     { dd[cur]   = val(line, "dataDir") }
      }
    }
    END {
      w = want + 0
      printf "user=%s\n", want
      printf "seen=%s\n", (w in seen) ? 1 : 0
      printf "fields=%s\n", (w in fields) ? 1 : 0
      printf "installed=%s\n", (w in inst) ? inst[w] : "missing"
      printf "notLaunched=%s\n", (w in nl) ? nl[w] : "missing"
      printf "stopped=%s\n", (w in st) ? st[w] : "missing"
      printf "dataDir=%s\n", (w in dd) ? dd[w] : "missing"
      printf "shape=%s\n", (w in shape) ? shape[w] : "none"
      printf "users_seen=%s\n", (users == "" ? "none" : users)
    }
  ' "$in"
}

# 装包侧的合取式判词：**装成功 = (设备上身份 == 本轮身份) ∧ (前台 user installed=true ∧ notLaunched=false)**
# 判红条件（按方案定稿）：前台用户 `installed=false` **或** 整份 dumpsys 里没有 `User <前台>` 那种带字段的块。
# 判红时**打出但绝不执行**处置命令 —— 状态归人改（同"quarantine 只 mv 不 rm"、"撞锁只让路不杀人"）。
# 返回：0=前台真跑得起来；1=判红（红字与可复制命令已打印）
mb_peruser_judge() {  # <dumpsys 文件|-> <前台用户号> <adb目标> <包名> [机器标签]
  local src="$1" fu="$2" target="$3" pkg="$4" machine="${5:-device}"
  local k v installed="missing" notlaunched="missing" seen=0 fields=0 shape="none" users="none"
  local parsed
  parsed="$(mb_peruser_parse "$src" "$fu")" || return 1
  while IFS='=' read -r k v; do
    case "$k" in
      installed) installed="$v" ;; notLaunched) notlaunched="$v" ;;
      seen) seen="$v" ;; fields) fields="$v" ;;
      shape) shape="$v" ;; users_seen) users="$v" ;;
    esac
  done <<EOF
$parsed
EOF
  MB_PERUSER_SEEN="$seen"; MB_PERUSER_FIELDS="$fields"; MB_PERUSER_INSTALLED="$installed"
  MB_PERUSER_NOT_LAUNCHED="$notlaunched"; MB_PERUSER_SHAPE="$shape"; MB_PERUSER_USERS="$users"
  MB_PERUSER_CMD="adb -s $target shell pm install-existing --user $fu $pkg"
  if [ "$seen" != "1" ]; then
    printf '✗ V3 判红：整份 dumpsys 里**没有** `User %s` 这一块（这份转储里出现过的用户：%s）—— 这台的前台用户根本没被登记\n' "$fu" "$users" >&2
  elif [ "$fields" != "1" ]; then
    printf '✗ V3 判红：`User %s` 那块里认不出 installed= / notLaunched= 字段（shape=%s）—— 那不是安装态块（实物里 `Queries:` 段就有这种诱饵），不能当"装上了"\n' "$fu" "$shape" >&2
  elif [ "$installed" != "true" ]; then
    printf '✗ V3 判红：前台用户 User %s 的 installed=%s（notLaunched=%s, shape=%s）—— adb 回 Success 也不算装上，这台现在跑不起来\n' "$fu" "${installed}" "$notlaunched" "$shape" >&2
  elif [ "$notlaunched" != "false" ]; then
    printf '✗ V3 判红：前台用户 User %s installed=true 但 notLaunched=%s —— 这颗在该用户名下从没起过一次，"装成功 = 真跑得起来"这条不成立\n' "$fu" "$notlaunched" >&2
  else
    printf '✓ V3 通过：前台用户 User %s installed=true ∧ notLaunched=false（解析形状：%s）\n' "$fu" "$shape"
    return 0
  fi
  printf '  ↳ 这台机器上现在出现过的用户块：%s\n' "$users" >&2
  printf '  ↳ 处置命令（**状态归人改，本脚本只打印、绝不执行**，与"quarantine 只 mv 不 rm"同一条纪律）：\n' >&2
  printf '        %s\n' "$MB_PERUSER_CMD" >&2
  printf '    执行前后各回读一次并留两帧原文（前：installed=false；后：installed=true ∧ notLaunched=false）。\n' >&2
  printf '    只许作用在本条线这一颗 %s 上；别的线的包一颗都不许 uninstall / pm clear。\n' "$pkg" >&2
  return 1
}

# 两路"前台用户"回读 —— **两路都要打进日志，不许只留一个数**（方案 V3 定稿的硬要求）。
# 主判据取 `am get-current-user`（装包侧真正影响 pm 安装态的那一路），`mCurrentUser` 作旁证；
# **两路不一致 ⇒ 判红**（不许自动挑一个顺眼的，那是拿猜测当设备状态）。
mb_foreground_users() {  # <adb 可执行> <adb目标> → 0=两路一致（MB_FU_PRIMARY 可用）；1=不一致或读不出
  local adb_bin="$1" target="$2" r1="" r2=""
  r1="$("$adb_bin" -s "$target" shell am get-current-user 2>&1 | tr -d '\r[:space:]')" || r1=""
  r2="$("$adb_bin" -s "$target" shell dumpsys activity users 2>&1 | tr -d '\r' | grep -m1 'mCurrentUser' | tr -d '[:space:]')" || r2=""
  MB_FU_PRIMARY_RAW="$r1"; MB_FU_SECONDARY_RAW="$r2"
  MB_FU_PRIMARY="$(printf '%s' "$r1" | sed -n 's/^\([0-9]\{1,3\}\)$/\1/p')"
  MB_FU_SECONDARY="$(printf '%s' "$r2" | sed -n 's/.*mCurrentUser[A-Za-z]*:\([0-9]\{1,3\}\).*/\1/p')"
  printf '· 前台用户两路回读（都原样贴，不许只留一个数）：\n'
  printf '    am get-current-user                        → %s\n' "${r1:-（读不出来）}"
  printf '    dumpsys activity users | grep mCurrentUser → %s\n' "${r2:-（读不出来）}"
  if [ -z "$MB_FU_PRIMARY" ]; then printf '✗ 前台用户读不出（am get-current-user=%s）—— 判红，不许猜一个用户号继续\n' "${r1:-空}" >&2; return 1; fi
  if [ -n "$MB_FU_SECONDARY" ] && [ "$MB_FU_PRIMARY" != "$MB_FU_SECONDARY" ]; then
    printf '✗ 两路前台用户不一致（%s vs %s）—— 判红。这台在用第二空间/分身这类东西，先查清再装，不许自动选一路\n' "$MB_FU_PRIMARY" "$MB_FU_SECONDARY" >&2
    return 1
  fi
  return 0
}

# 取证先于动作（死规矩）：把设备侧的原始回读**原样重定向**落盘，文件头记下命令原文 / adb 目标 / 两路前台 / 时间戳。
# 这份东西同时是 `--self-test` 的喂食源 —— 自测喂实物，不喂记忆里敲的字面串。
mb_evidence_dir() {  # <机器标签> <身份> → 目录（不创建）
  local tag="${1:-device}" id="${2:-unknown}"
  printf '%s/%s-%s\n' "${MB_EVIDENCE_ROOT:-${MB_PROJECT_ROOT:-$PWD}/tmp/evidence}" \
    "$(printf '%s' "$tag" | tr -c 'A-Za-z0-9._-' '-')" \
    "$(printf '%s' "$id"  | tr -c 'A-Za-z0-9._·-' '-')"
}
mb_evidence_capture() {  # <输出文件> <adb 可执行> <adb目标> <包名> <阶段标签> → 0=落盘成功
  local out="$1" adb_bin="$2" target="$3" pkg="$4" stage="${5:-pre-action}"
  mkdir -p "$(dirname "$out")" 2>/dev/null || { echo "✗ 建不出取证目录：$(dirname "$out")" >&2; return 1; }
  {
    printf '### MusicBox V3 取证（原样重定向，一个字节没加工）\n'
    printf '### 阶段：%s\n' "$stage"
    printf '### 取证时间戳（本机 %s）：%s\n' "${MB_TZ:-Asia/Shanghai}" "$(date '+%F %T %z')"
    printf '### adb 可执行：%s            adb 目标：%s            包名：%s\n' "$adb_bin" "$target" "$pkg"
    printf '### 本机 adb 侧设备状态：%s\n' "$("$adb_bin" -s "$target" get-state 2>&1 | tr -d '\r')"
    printf '### 命令原文：adb -s %s shell am get-current-user\n' "$target"
    printf '### 命令原文：adb -s %s shell dumpsys activity users | grep mCurrentUser\n' "$target"
    printf '### 两路前台用户回读：am get-current-user=%s | mCurrentUser=%s\n' \
      "${MB_FU_PRIMARY_RAW:-未读}" "${MB_FU_SECONDARY_RAW:-未读}"
    printf '### 前台用户（本份实物自述，自测与判词都从这里取，不敲字面串）：%s\n' "${MB_FU_PRIMARY:-未读}"
    printf '### 命令原文：adb -s %s shell pm list packages | grep -i musicbox\n--- pm list packages 原文 ---\n' "$target"
    "$adb_bin" -s "$target" shell pm list packages 2>&1 | grep -i musicbox
    printf '### 命令原文：adb -s %s shell pm path %s\n--- pm path 原文（空＝前台用户没有这份代码路径，V3 的形状之一）---\n' "$target" "$pkg"
    "$adb_bin" -s "$target" shell pm path "$pkg" 2>&1
    printf '### 命令原文：adb -s %s shell dumpsys package %s\n--- dumpsys package 原文（逐字，未过滤）---\n' "$target" "$pkg"
    "$adb_bin" -s "$target" shell dumpsys package "$pkg" 2>&1
  } > "$out" 2>&1 || { echo "✗ 取证落盘失败：$out" >&2; return 1; }
  [ -s "$out" ] || { echo "✗ 取证文件是空的：$out —— 空的实物不算实物" >&2; return 1; }
  printf '· 取证已落盘（%s 阶段）：%s（%s 字节）\n' "$stage" "$out" "$(stat -c %s "$out" 2>/dev/null || echo '?')"
  printf '· 这份实物就是 V3 那条判词的存在前提；它不存在 ⇒ 那条判词与 --self-test 的那两档都不许存在。\n'
  return 0
}
# ── 互斥：同一条产物路径上，同一时刻只许有一条线在编 ─────────────────────────
# 15:02 那次"别人往共用路径放了颗包、被我们的构建按设计删掉"的根因之一就是**并发**：
# 两条线同时写 build/app/outputs/flutter-apk/app-debug.apk。reserve 也可能被并发打穿
# （两个进程都看到同一个最大 M → 编出同一个 versionName → 又被 PackageManager 跳过）。
# 只用 mkdir 原子性 + pid 文件（老板的规矩：**杀进程只许 pid 文件，永远不许 pgrep -f/pkill -f**；
# 这里更不杀，只让路 —— 撞锁的人自己退，谁也不动谁）。
# **两把锁**（2026-12-01）：scratch（gradle 落地区，两条线共用）与 line-scoped 权威目录各一把。
# 只锁 scratch 不够 —— 权威目录也会被上一轮的僵尸产物或别人手放的包污染；只锁权威也不够 ——
# 搬家那一刻动的是 scratch。加锁顺序**固定**为先 scratch 后 line（两处都按这个顺序就不会互锁死）。
mb_lock() {  # <lockdir> [ttl秒] ；返回 0=拿到锁（必须配对 mb_unlock，它会放掉本进程拿到的**全部**锁）
  local lockdir="$1" ttl="${2:-1800}" now owner since
  mkdir -p "$(dirname "$lockdir")" 2>/dev/null || true
  if mkdir "$lockdir" 2>/dev/null; then
    printf 'pid=%s\nstarted=%s\nwho=%s\n' "$$" "$(date '+%Y-%m-%dT%H:%M:%S%z')" "${MB_SC_BUILDER:-agent_build}" > "$lockdir/owner" 2>/dev/null
    MB_LOCK_DIR="$lockdir"; MB_LOCK_DIRS+=("$lockdir")
    return 0
  fi
  now="$(date +%s)"
  since="$(stat -c %Y "$lockdir" 2>/dev/null || echo 0)"
  owner="$(cat "$lockdir/owner" 2>/dev/null | tr '\n' ' ')"
  if [ $(( now - since )) -gt "$ttl" ]; then
    echo "⚠ 锁 $lockdir 已过期（$(( now - since )) 秒 > ${ttl}s，持有者：${owner:-未知}），判定为崩溃残留，接管它"
    rmdir "$lockdir" 2>/dev/null || true
    mkdir "$lockdir" 2>/dev/null || { echo "✗ 抢锁失败：$lockdir（并发构建中，不硬抢）" >&2; return 1; }
    printf 'pid=%s\nstarted=%s\nwho=%s\ntookover=1\n' "$$" "$(date '+%Y-%m-%dT%H:%M:%S%z')" "${MB_SC_BUILDER:-agent_build}" > "$lockdir/owner" 2>/dev/null
    MB_LOCK_DIR="$lockdir"; MB_LOCK_DIRS+=("$lockdir")
    return 0
  fi
  echo "✗ 另一个构建正占着这条产物路径的锁：$lockdir（${owner:-无 owner 文件}）" >&2
  echo "  本脚本**不会去杀它**（只让路）。等它编完再来，或让持有者自己收工；锁超过 ${ttl}s 未动才会被当残留接管。" >&2
  return 1
}
mb_unlock() {   # 放掉本进程拿到的全部锁（owner 文件只删自己写的那份，rmdir 只在空目录时成功 ⇒ 不会误拆别人的锁）
  local d
  for d in ${MB_LOCK_DIRS[@]+"${MB_LOCK_DIRS[@]}"}; do
    [ -n "$d" ] || continue
    unlink "$d/owner" 2>/dev/null || true
    rmdir "$d" 2>/dev/null || true
  done
  MB_LOCK_DIRS=(); MB_LOCK_DIR=""
  return 0
}

# ── 移开（**永远 mv，永不 rm**）──────────────────────────────────────────────
# 目标名：<quarantine>/<yyyyMMddHHmmss>-<sha8>-<原包名|nopath>-<tag>-<原文件名>
mb_quarantine() {
  local apk="$1" qdir="$2" tag="${3:-foreign}" verdict="${4:-foreign}" reason="${5:-}"
  [ -f "$apk" ] || return 0
  mkdir -p "$qdir" || { echo "✗ 建 quarantine 失败：$qdir" >&2; return 1; }
  local sha8 pkg name stamp base dest
  sha8="$(mb_sha256 "$apk")"; sha8="${sha8:0:8}"; [ -n "$sha8" ] || sha8="nosha"
  pkg="${MB_OWN_PACKAGE:-}"; [ -n "$pkg" ] || pkg="nopath"
  pkg="$(printf '%s' "$pkg" | tr -c 'A-Za-z0-9._-' '_')"
  stamp="$(date +%Y%m%d%H%M%S)"
  base="$(basename "$apk")"
  dest="$qdir/$stamp-$sha8-$pkg-$tag-$base"
  # 同名不覆盖（证据不许被盖掉）
  local i=1; while [ -e "$dest" ]; do dest="$qdir/$stamp-$sha8-$pkg-$tag-$i-$base"; i=$((i+1)); done
  mv -v -- "$apk" "$dest" || { echo "✗ 移开失败（没移走就算没处置）：$apk → $dest" >&2; return 1; }
  echo "  ↳ 移开留证：$dest"
  echo "  ↳ 归属判定：$verdict；依据：${reason:-未给}"
  local sc; sc="$(mb_sidecar_path "$apk")"
  if [ -f "$sc" ]; then mv -v -- "$sc" "$dest.manifest.json" && echo "  ↳ sidecar 一并移入：$dest.manifest.json"; fi
  QUARANTINE_LAST="$dest"
  return 0
}

# ── 独立 CLI：给别人自查用（只读，一个字节都不改）────────────────────────────
mb_cli() {
  local cmd="${1:-}"; shift || true
  case "$cmd" in
    aapt-path) mb_resolve_aapt || { echo "✗ 找不到 aapt（给 MB_AAPT=/path/to/aapt，或 MB_LOCAL_PROPERTIES=…/local.properties）" >&2; return 3; } ;;
    identity)
      # 只读预览：**没有时钟参与**。同一份内容重复跑，输出必须逐字一样（这是 V1 的机检面，
      # scripts/verify_capability_manifest.mjs --self-test 的「同 commit 重跑必须同身份」那一档就调这条）。
      local root="${1:-$PWD}" dirty="${2:-}" line="${3:-${MB_LINE_ID-agent}}" ledger="${4:-}" extraLedgers=()
      [ -n "$dirty" ] || dirty=0
      [ -n "$ledger" ] && { extraLedgers=("${@:5}"); ledger="${4}"; }
      local g d cn
      g="$(mb_git_short "$root")"
      if [ -z "${2:-}" ]; then   # 没人显式给 dirty 就现读工作区（读不到 ⇒ 当脏处理并说破）
        d="$(mb_git_dirty_count "$root")" || d=""
        [ -n "$d" ] && { [ "$d" = "0" ] && dirty=0 || dirty=1; } || { dirty=1; echo "! 读不到 git 工作区状态 ⇒ 按脏处理（V4 的保守侧）" >&2; }
      fi
      # 脏树 ⇒ 身份要并上构建输入指纹（V1 补）；这里现算一次，与构建侧同一函数同一口径
      local vfp=""
      [ "$dirty" = "1" ] && vfp="$(mb_build_input_fingerprint_hex 2>/dev/null || true)"
      cn="$(mb_identity_of "$g" "$dirty" "$line" "${vfp:-}")" || return 1
      echo "git=$g"
      echo "dirty=$dirty"
      echo "lineId=$line"
      echo "versionName=$cn"
      echo "身份来源规则：versionName=<git 短哈希>$([ "$dirty" = 1 ] && echo '[-dirty+<构建输入指纹前 6 位>]')·<lineId>；**身份里没有时钟**（脏树并 +fp6 是 V1 补，lead 2026-12-02 拍板：内容变了身份必须跟着变）"
      if [ -n "$ledger" ]; then
        local base reuse src code
        base="$(mb_ledger_max_code "$ledger" ${extraLedgers[@]+"${extraLedgers[@]}"})"
        reuse="$(mb_ledger_code_of_identity "$cn" "$ledger" ${extraLedgers[@]+"${extraLedgers[@]}"})" || reuse=""
        if [ -n "$reuse" ]; then src="reuse（台账已有这个身份 ⇒ 复用它的号，不 mint）"; code="$reuse"
        else src="mint（台账里没有 ⇒ 历史最大值 + 1）"; code=$(( base + 1 )); fi
        echo "ledger=$ledger"
        echo "versionCode=$code"
        echo "号的来源=$src（台账历史最大号=$base，上界 $MB_VERSION_CODE_MAX）"
      else
        echo "（没给 ledger ⇒ 只报身份，不预报 versionCode：号是台账的函数，不看台账就是猜）"
      fi
      ;;
    fingerprint)   # 构建输入指纹（同一份内容重复跑必须逐字相等；改一个 Dart 字节必须变）
      mb_build_input_fingerprint_hex
      ;;
    peruser)       # 只读取证解析：<dumpsys 文件|-> <前台用户号> —— node 的 --self-test 也调这一条，判词只此一处
      mb_peruser_parse "${1:?用法: mb_apk_identity.sh peruser <dumpsys文件|-> <用户号>}" "${2:?要带用户号}"
      ;;
    peruser-judge) # 判定 + 打印处置命令（**绝不执行**）：<file|-> <uid> <adb目标> <包名> [机器标签]
      mb_peruser_judge "${1:?}" "${2:?}" "${3:?}" "${4:?}" "${5:-device}"
      ;;
    install-allowed)  # V4 脏包闸门（给自测/别人自查用）：<versionName> [dirty 条数]
      mb_assert_install_allowed "${1:?}" "${2:-0}"
      ;;
      probe)         # 设备侧连通性只读探测（装包入口前置检查 / mb_versions.sh devices / 机检都用它）：<adb目标> [包名] [config.dart]
        local tgt="${1:?用法: mb_apk_identity.sh probe <adb目标> [包名] [config.dart]}"
        local pk="${2:-com.musicbox.musicbox.agent}"
        local cfg="${3:-${MB_PROJECT_ROOT:-$PWD}/src/app/lib/core/config.dart}"
        local bu url rc
        bu="$(mb_device_base_url "${MB_ADB:-adb}" "$tgt" "$pk" "$cfg")" || { echo "✗ 读不出这台要连的基址（shared_prefs 里没有 flutter.cfg_base_url，config.dart 也读不出默认值）"; return 1; }
        url="${bu%%|*}"; src="${bu#*|}"
        echo "基址       : $url（来源：$src）"
        mb_device_http_probe "${MB_ADB:-adb}" "$tgt" "$url"; rc=$?
        [ "$rc" = 0 ] && echo "判定       : 这台**连得上**它要连的服务端"
        [ "$rc" = 1 ] && echo "判定       : **这不是装包失败，是这台连不上服务端**（$url）"
        [ "$rc" = 2 ] && echo "判定       : 连通性**未测**（设备侧没有 http 工具）—— 别当「通」，也别当「不通」"
        return $rc
        ;;
      v4-exempt)     # V4 "脏的是谁"（只读，给 node 自测/别人自查用）：<apk> <期望的干净身份> <本轮指纹>
        if mb_v4_artifact_is_clean "${1:-}" "${2:-}" "${3:-}"; then
          echo "V4 豁免：要装的这颗（$2）身份干净，且 sidecar 构建输入指纹与本轮现算逐字相等 ⇒ 工作区脏掉的文件没进这颗包"
          return 0
        fi
        echo "V4 不豁免：这颗的身份不是「$2」（或它带 -dirty / 读不出 sidecar），或它的 buildInputFingerprint 与本轮现算不等 ⇒ 照旧走脏包闸门"
        return 1
        ;;
    classify|verify)
      local apk="${1:?用法: mb_apk_identity.sh <classify|verify> <apk> [期望包名] [ledger] [额外ledger…]}"; shift || true
      local expect="${1:-com.musicbox.musicbox.agent}"; shift || true
      local ledger=""
      if [ "${1:-}" = "--" ]; then
        ledger="${2:-}"
        if [ "$#" -gt 2 ]; then shift 3; else set --; fi
      elif [ "$#" -gt 0 ]; then
        ledger="$1"; shift
      fi
      local -a extra=("$@")
      mb_classify "$apk" "$expect" "$ledger" ${extra[@]+"${extra[@]}"}; local rc=$?
      printf 'apk          : %s\n' "$apk"
      printf 'size/mtime   : %s bytes / %s\n' "$(stat -c %s "$apk" 2>/dev/null || echo '?')" "${MB_OWN_MTIME_ISO:-?}"
      printf 'sha256       : %s\n' "${MB_OWN_SHA:-?}"
      printf 'aapt package : %s\n' "${MB_OWN_PACKAGE:-?}"
      printf 'aapt version : %s (versionCode=%s)\n' "${MB_OWN_VERSION_NAME:-?}" "${MB_OWN_VERSION_CODE:-?}"
      printf '期望包名     : %s\n' "$expect"
      printf '归属         : %s\n' "${MB_OWN_VERDICT:-?}"
      printf '依据         : %s\n' "${MB_OWN_REASON:-}"
      [ -n "${MB_OWN_PATH_DRIFT:-}" ] && printf '位置漂移     : %s\n' "$MB_OWN_PATH_DRIFT"
      if [ -n "${MB_OWN_SIDECAR:-}" ] && [ -f "$MB_OWN_SIDECAR" ]; then
        printf 'sidecar      : %s\n' "$MB_OWN_SIDECAR"
        sed 's/^/    /' "$MB_OWN_SIDECAR"
      fi
      [ "$cmd" = verify ] && { [ "$rc" -eq 0 ] && echo "✓ 可装：包体、sidecar、ledger 三方一致" || { echo "✗ 不可装（rc=$rc）—— 装之前按它核验，别看文件名"; }; }
      return "$rc"
      ;;
    paths)
      mb_print_paths "· 这条线的产物路径（两个，别抓错 —— 权威那颗才是"要装的"）："
      ;;
    ""|-h|--help|help)
      sed -n '1,46p' "${BASH_SOURCE[0]}"
      echo "命令：aapt-path | paths [提示行] | identity [repo] [dirty] [lineId] [ledger] [额外ledger…] | fingerprint | peruser <dumpsys文件|-> <uid> | peruser-judge <file|-> <uid> <adb目标> <包名> [机器] | install-allowed <versionName> [dirty条数] | classify <apk> [期望包名] [ledger] [额外ledger…] | verify <apk> [期望包名] [ledger] [额外ledger…]"
      echo "（identity/fingerprint/peruser 都是只读：**身份与号都不是时钟的函数**，同一份内容重复跑输出必须逐字一样）"
      echo "（paths 一次打全 scratch 与权威两条路径 —— 抓错那颗就是今天装错包的形状）"
      ;;
    *) echo "✗ 未知命令：$cmd（--help 看用法）" >&2; return 2 ;;
  esac
}

# 只有被直接执行时才跑 CLI；被 source 时只定义函数
if [ "${BASH_SOURCE[0]}" = "$0" ]; then mb_cli "$@"; fi
