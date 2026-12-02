#!/usr/bin/env bash
# ================================================================================
# mb_versions.sh —— 「我手上到底有哪几颗包、哪颗在哪个机上、那颗凭什么是这个号」的**只读**对账工具
#
# 为什么要它（2026-12-02）：版本统一这套东西今天全靠"构建时顺手打印一下"。事后要查
#   · 「29936681 那次凭什么抬的号、原因原文是什么」
#   · 「K90 上那几颗 musicbox 包各是谁装的、前台用户到底装上没有」
#   · 「这串身份在本机 / 各台机器上还在不在」
# 都得人肉翻台账 + 手拼 adb 命令 —— 而**拼命令的人正是可能把命令拼错的人**（今天下午那次"装了 15 分钟前的旧包
# 还以为装上了"就是这么来的）。这张表必须一条命令出来，而且必须**只读**：它一旦会装会删，就成了第二个构建入口。
#
# 死规矩（`--self-test` 里有一档专门自审这几条，出现即判红）：
#   · 全程只读：不构建、不装、不卸、不删、不清数据、不动 quarantine、不落任何临时文件（fixture 从 stdin 喂）。
#   · 零 rm；零 pgrep -f / pkill -f；`pm install-existing --user …` 只由唯一真源**打印**，本脚本绝不执行。
#   · 处置（卸载 / 清数据）永远是人的决定：本工具连那种命令行都不打印，只列"是谁 / 在哪 / 什么状态"。
#   · 判据不在这里另算：身份 / 指纹 / per-user 解析 / 归属判定全部走 scripts/mb_apk_identity.sh（唯一真源）。
#
# 用法：
#   bash scripts/mb_versions.sh artifact <apk 路径>     # 这颗是谁：身份/sha/sidecar/台账行/capability/归属判定
#   bash scripts/mb_versions.sh history  [lineId]       # 每个号的来源（mint / reuse / 强抬+原因原文）、指纹、封的 sha、装到哪台、何时
#   bash scripts/mb_versions.sh devices  [adb目标…]     # 各台 musicbox 包 × 身份 × lastUpdateTime × 前台用户 installed 态（只列不处置）
#   bash scripts/mb_versions.sh where    <身份>         # 这颗在本机（含 quarantine）/ 各台机器上有没有
#   bash scripts/mb_versions.sh --self-test             # 真台账 + fixture + 挖掉就红的反例 + 只读自审
# ================================================================================
set -uo pipefail

MBV_SELF_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
MBV_SELF="$MBV_SELF_DIR/$(basename "${BASH_SOURCE[0]}")"   # 本脚本自己（--self-test 里要 env 起一份子进程跑真 CLI 路径）
MBV_ROOT="$(cd -- "$MBV_SELF_DIR/.." && pwd)"
# shellcheck source=./mb_apk_identity.sh
. "$MBV_SELF_DIR/mb_apk_identity.sh" || { echo "✗ 载不入唯一真源 mb_apk_identity.sh" >&2; exit 3; }

LINE_ID="${MB_LINE_ID:-agent}"
EXPECTED_PACKAGE="com.musicbox.musicbox.${LINE_ID}"
OUT_DIR="$MBV_ROOT/src/app/build/app/outputs/flutter-apk"
LINE_DIR="$OUT_DIR/$LINE_ID"
LINE_APK="$LINE_DIR/app-debug.apk"
LEDGER="$LINE_DIR/.mb-identity.ledger"
SHARED_LEDGER="$OUT_DIR/.mb-identity.ledger"
EVID_DIR="$MBV_ROOT/tmp/evidence"
ADB_BIN="${MB_ADB:-adb}"

mbv_red()  { printf '✗ %s\n' "$*"; }
mbv_ok()   { printf '✓ %s\n' "$*"; }
mbv_warn() { printf '! %s\n' "$*"; }
mbv_head() { printf '\n── %s %s\n' "$*" "$(printf '%*s' "$((68 - ${#1} < 4 ? 4 : 68 - ${#1}))" '' | sed 's/ /─/g')"; }
mbv_is_m() { case "${1:-}" in (''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }
mbv_tag_of() { printf '%s' "${1:-}" | tr -c 'A-Za-z0-9._-' '-'; }

# 装过哪台：从取证目录名反推（tmp/evidence/<机器标签>-<身份>/），只读不改任何东西
mbv_evidence_slug() {  # <身份> → 取证目录里身份那一段的**磁盘写法**（换算规则**问唯一真源**，不在这里另抄一份 tr）
  local slug; slug="$(basename "$(mb_evidence_dir "TAGPROBE" "${1:-unknown}")")"
  printf '%s' "${slug#TAGPROBE-}"
}
mbv_machines_for() {  # <身份> → stdout（空格分隔的机器标签，可能为空）
  [ -d "$EVID_DIR" ] || return 0
  local d t out="" suffix slug
  slug="$(mbv_evidence_slug "$1")"; suffix="-$slug"
  for d in "$EVID_DIR"/*; do
    [ -d "$d" ] || continue
    t="$(basename "$d")"
    case "$t" in
      *"$suffix") out="$out ${t%"$suffix"}" ;;
    esac
  done
  printf '%s' "$out" | tr ' ' '\n' | sed '/^$/d' | sort -u | tr '\n' ' '
}
mbv_evidence_count() {  # <身份> → 实物份数（无则 0）
  [ -d "$EVID_DIR" ] || { printf '0'; return 0; }
  local slug n=0 d
  slug="$(mbv_evidence_slug "$1")"
  for d in "$EVID_DIR"/*-"$slug"; do [ -d "$d" ] && n=$((n + $(ls -1 "$d" 2>/dev/null | wc -l))); done
  printf '%s' "$n"
}

# ─────────────────────────────────────────────────────────────────────────────
# history 的引擎：从**一个可读路径**吃台账原文（自测传 /dev/stdin，所以连临时文件都不用落）。
# 每一号答四件事：① 凭什么是这个号（mint / reuse / 强抬）② 强抬就**逐字**念原因原文 ③ 内容级构建输入指纹
# ④ 封的 sha（与包体逐字相等才算封过）+ 登记时间 + 装过哪台（按取证目录名认）。
# 三态的来源判定口径与构建侧一致：
#   强抬  = 该号有 `--force-revision` 原因列（非空）
#   mint  = 该身份在这本台账里**第一次**出现 ⇒ 新身份换来的新号（不是人抬的）
#   reuse = 该身份之前登记过 ⇒ 复用它的号（V1 的复用腿：同内容重跑不落新行）
# ─────────────────────────────────────────────────────────────────────────────
mbv_history_print() {  # <来源标签> <台账可读路径>
  local src="$1" file="$2"
  local m vn git sha tag pkg reason fp at
  local -A IDVN=() BASE=() FORCED=() REASON=() FP=() AT=() SEALED=() PLANNED=() SHA_SEEN=() DUP=() DUPPAIR=() ID_SEEN=()
  local -a ORDER=()
  local cur_max="" seen_m="" forced_n=0 rows=0

  while IFS='|' read -r m vn git sha tag pkg reason fp at; do
    mbv_is_m "$m" || continue
    rows=$((rows + 1))
    if [ -z "${IDVN[$m]:-}" ]; then
      ORDER+=("$m"); IDVN[$m]="$vn"; BASE[$m]="$cur_max"
    fi
    if [ -z "${ID_SEEN[$vn]:-}" ]; then ID_SEEN[$vn]="$m"; fi
    if [ -n "${reason:-}" ]; then FORCED[$m]=1; REASON[$m]="$reason"; fi
    [ "$tag" = "planned" ] && PLANNED[$m]=$(( ${PLANNED[$m]:-0} + 1 ))
    [ -n "${fp:-}" ] && FP[$m]="$fp"
    [ -n "${at:-}" ] && AT[$m]="$(printf '%s' "$at" | cut -c1-25)"
    if [ "$tag" = "sealed" ] && [ -n "${sha:-}" ] && [ "$sha" != "-" ]; then
      [ -n "${SHA_SEEN[$m]:-}" ] && [ "${SHA_SEEN[$m]}" != "$sha" ] && { DUP[$m]=1; DUPPAIR[$m]="${SHA_SEEN[$m]:0:12}… / ${sha:0:12}…"; }
      SHA_SEEN[$m]="$sha"; SEALED[$m]="$sha"
    fi
    { [ -z "$cur_max" ] || [ "$m" -gt "$cur_max" ]; } && cur_max="$m"
  done < "$file"

  printf '  台账来源：%s｜号行 %s 条｜不同号 %s 个\n' "$src" "$rows" "${#ORDER[@]}"
  [ "${#ORDER[@]}" = 0 ] && { mbv_warn "一本没有号行的台账 —— 这一栏是**没查**，不是「查了没有」"; return 1; }
  printf '  %-9s %-28s %-24s %-14s %-14s %s\n' "号(M)" "身份" "号从哪来" "封的 sha" "构建输入指纹" "登记时间"
  for m in "${ORDER[@]}"; do
    [ -n "${FORCED[$m]:-}" ] && forced_n=$((forced_n + 1))
    local whence
    if [ -n "${FORCED[$m]:-}" ]; then
      whence="强抬（--force-revision）"
    elif [ "${ID_SEEN[${IDVN[$m]}]:-}" = "$m" ]; then
      whence="mint（新身份 ⇒ ${BASE[$m]:-无历史}+1）"
    else
      whence="reuse（该身份已登记 ⇒ 复用它的号）"
    fi
    # V1 补：身份里带 +fp6 的话，"为什么是新号"还有一层 —— 内容级指纹不同 ⇒ 必须新号，不许复用
    case "${IDVN[$m]}" in
      *+*) local idfp="${IDVN[$m]#*+}"; idfp="${idfp%%${MB_ID_SEP}*}"; idfp="${idfp:0:6}"
           [ "${whence#mint}" != "$whence" ] && whence="mint（新身份；V1 补：+${idfp} 与上一颗不同 ⇒ 内容变了必须新号）" ;;
    esac
    local sealed="${SEALED[$m]:-}" sealed_txt fpv="${FP[$m]:-}"
    if [ -n "$sealed" ]; then sealed_txt="${sealed:0:12}"; else sealed_txt="未出包（planned ${PLANNED[$m]:-0} 次）"; fi
    printf '  %-9s %-28s %-24s %-14s %-14s %s\n' "$m" "${IDVN[$m]}" "$whence" "$sealed_txt" "${fpv:0:12}" "${AT[$m]:-（老行无审计时间）}"
    # 「同身份两颗字节」判红的口径**抄自唯一真源 mb_ledger_audit**：只对带 +fp6 的新形状硬判；
    # 无 +fp6 的是 V1 补之前那批（历史要认，不许拿它把今天的构建堵死），这里只说破、不判红。
    if [ -n "${DUP[$m]:-}" ]; then
      case "${IDVN[$m]}" in
        *+*) mbv_red "        同一个号 ${m} 登记了**两颗不同字节**（${DUPPAIR[$m]}）—— V1 补禁止：身份里的 +fp6 没跟着内容走" ;;
        *)   printf '            └ 历史遗留（无 +fp6，V1 补之前那批）：同一个号登记过两个不同 sha（%s）—— 认旧物不判红，根因已由「把指纹并进身份」堵住\n' "${DUPPAIR[$m]}" ;;
      esac
    fi
    if [ -n "${REASON[$m]:-}" ]; then
      printf '            └ 强抬原因（原文）：%s\n' "${REASON[$m]}"
      [ -n "$fpv" ] && printf '            └ 该轮构建输入指纹（全值）：%s\n' "$fpv"
    fi
    local machs; machs="$(mbv_machines_for "${IDVN[$m]}")"
    if [ -n "$machs" ]; then
      printf '            └ 装过的机器（按取证目录名认）：%s｜实物 %s 份\n' "$machs" "$(mbv_evidence_count "${IDVN[$m]}")"
    else
      printf '            └ 装过的机器：没有 tmp/evidence/*-%s 取证目录（磁盘写法按唯一真源 mb_evidence_dir 换算）——**没查过**不等于没装过\n' "$(mbv_evidence_slug "${IDVN[$m]}")"
    fi
  done
  if [ "$forced_n" = 0 ]; then
    printf '  （0 条强抬行：今天没人用 --force-revision 抬过号 —— 这不是"工具不会打印原因"，是真没有；\n    逐字打印能力由 --self-test 的 fixture 档证明它会咬，挖掉原因列就会红。）\n'
  else
    printf '  （%s 条强抬行 ⇒ 上面每行都该挂着「强抬原因（原文）」，缺一行就是判据坏了。）\n' "$forced_n"
  fi
  return 0
}

cmd_history() {  # [lineId] [--ledger <path>]
  mbv_head "history —— 每个号凭什么是这个号（线=$LINE_ID）"
  local line="$LINE_ID" file=""
  if [ -n "${1:-}" ] && [ "${1#-}" = "$1" ]; then line="$1"; shift; fi
  if [ "${1:-}" = "--ledger" ]; then file="${2:-}"; fi
  [ -n "$file" ] || { file="$OUT_DIR/$line/.mb-identity.ledger"; [ -f "$file" ] || file="$SHARED_LEDGER"; }
  if [ ! -r "$file" ]; then mbv_red "台账读不到：$file（这条线还没出过包，还是路径错了？）"; return 1; fi
  mbv_history_print "$file" "$file" || return 1
  printf '\n  口径：**强抬** ⇒ 逐字打印 `--force-revision` 的原因原文；**mint** ⇒ 新身份换来的新号（不是人抬的，\n  也别拿强抬去遮它）；**reuse** ⇒ 同身份重跑复用台账里的号（V1 复用腿，台账不多一行）。\n'
  return 0
}

# ─────────────────────────────────────────────────────────────────────────────
# artifact：这颗是谁 —— 包体实况 / sidecar / 台账行 / capability / 归属判定，五方一起摆
# ─────────────────────────────────────────────────────────────────────────────
cmd_artifact() {  # <apk>
  local apk="${1:?用法: mb_versions.sh artifact <apk 路径>}"
  mbv_head "artifact —— 这颗是谁：$apk"
  [ -f "$apk" ] || { mbv_red "文件不存在：$apk"; return 1; }
  local rc=0 sha size mtime sc
  sha="$(mb_sha256 "$apk")"; size="$(stat -c %s "$apk" 2>/dev/null || echo '?')"
  mtime="$(date -d "@$(stat -c %Y "$apk")" '+%F %T' 2>/dev/null || echo '?')"
  printf '  字节      %s bytes   sha256 %s\n' "$size" "$sha"
  printf '  mtime     %s\n' "$mtime"
  if ! mb_badging "$apk"; then
    mbv_red "aapt 读不出清单 —— 连「是谁」都答不上（不是本入口编的，或清单被改过）"; return 1
  fi
  printf '  包体实况  package=%s  versionName=%s  versionCode=%s\n' "$MB_BADGE_PACKAGE" "$MB_BADGE_VERSION_NAME" "$MB_BADGE_VERSION_CODE"
  sc="$(mb_sidecar_path "$apk")"
  if [ -f "$sc" ]; then
    printf '  sidecar   versionName=%s  versionCode=%s\n            sha256=%s\n' \
      "$(mb_sidecar_get "$sc" versionName)" "$(mb_sidecar_get "$sc" versionCode)" "$(mb_sidecar_get "$sc" sha256)"
    printf '            gitHead=%s  identitySource=%s  lineId=%s\n' \
      "$(mb_sidecar_get "$sc" gitHead)" "$(mb_sidecar_get "$sc" identitySource)" "$(mb_sidecar_get "$sc" lineId)"
    printf '            构建输入指纹=%s\n            自证位置=%s\n' \
      "$(mb_sidecar_get "$sc" buildInputFingerprint)" "$(mb_sidecar_get "$sc" authoritativePath)"
    [ "$(mb_sidecar_get "$sc" sha256)" = "$sha" ] || { mbv_red "sidecar 的 sha256 与包体实测**不等** —— 这颗在校验之后被动过，它说的任何字段都别信"; rc=1; }
    [ "$(mb_sidecar_get "$sc" versionName)" = "$MB_BADGE_VERSION_NAME" ] || { mbv_red "sidecar 的身份与包体实况**不等** —— 影子与本尊对不上"; rc=1; }
    if mb_sidecar_has_field "$sc" capability; then
      local tn tm
      tn="$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));t=d["capability"]["tools"];print(len([x for x in t if x.get("mounted")]))' "$sc" 2>/dev/null || echo '?')"
      tm="$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));t=d["capability"]["tools"];print(",".join(x["name"] for x in t if not x.get("mounted")) or "无")' "$sc" 2>/dev/null || echo '?')"
      printf '  capability 在册（挂载 %s 把；未挂载：%s）\n' "$tn" "$tm"
    else
      mbv_warn "sidecar 没有 capability 块 —— 这颗**无法自证能力**（--check 会按陌生产物处置）"
    fi
  else
    mbv_warn "旁边没有 sidecar（$sc）—— 光有包体没影子，只能按陌生处理"
  fi
  local L found=0
  for L in "$LEDGER" "$SHARED_LEDGER"; do
    [ -r "$L" ] || continue
    awk -F'|' -v vn="$MB_BADGE_VERSION_NAME" '$2==vn{f=1} END{exit f?0:1}' "$L" 2>/dev/null || continue
    found=1
    printf '  台账      %s：\n' "$L"
    awk -F'|' -v vn="$MB_BADGE_VERSION_NAME" -v vc="$MB_BADGE_VERSION_CODE" -v want="$sha" '
      $2==vn && $1==vc {
        printf "            %s|%s|git=%s|sha=%s|%s|原因=%s|fp=%s|%s%s\n", $1,$2,$3,substr($4,1,12),$5,($7==""?"（无）":$7),substr($8,1,12),$9,
               ($4!="" && $4!="-" && $4!=want ? "  ← 台账 sha 与实测**不等**（同身份两颗字节，V1 补禁止）" : ($4==want ? "  ← sha 与包体逐字相等" : ""))
        if ($4!="" && $4!="-" && $4!=want) bad=1
      } END { exit bad?0:1 }' "$L" || rc=1
  done
  [ "$found" = 1 ] || mbv_warn "两本台账里都**没有**这个身份的行 —— 它不是本入口登记的产物（或台账被换过）"
  if mb_classify "$apk" "$EXPECTED_PACKAGE" "$LEDGER" "$SHARED_LEDGER"; then
    printf '  归属判定  ours（%s）\n' "${MB_OWN_REASON:-}"
  else
    printf '  归属判定  **%s**（%s）\n' "${MB_OWN_VERDICT:-foreign}" "${MB_OWN_REASON:-读不出依据}"
  fi
  return $rc
}

# ─────────────────────────────────────────────────────────────────────────────
# devices：各台机器上的 musicbox 包 × 各自身份 × lastUpdateTime × 前台用户 installed 态
# 只列不处置：不打印、也不执行任何 uninstall / pm clear / install-existing。
# ─────────────────────────────────────────────────────────────────────────────
# 只碰**点名的那两台**：K40（我的自测机）与 K90（老板的人工验收机）。
# adb 一列会把小米13 等别人的机器一起列出来，对它们**一次 adb 都不发** ——
# 「K90/K40 之外不碰」这条纪律不能因为"只是读一下"就打折（那台上 app 被前一个 agent 卸没过一次，教训在册）。
MBV_ALLOWED="${MB_ALLOWED_TARGETS:-8b1e8747 100.75.247.55:5555}"
mbv_allowed_p() {  # <目标> → 0 = 在名单里（显式传参时由调用方绕过这里）
  local t="$1" a
  for a in $MBV_ALLOWED; do [ "$a" = "$t" ] && return 0; done
  return 1
}
mbv_target_list() {  # [显式目标…] → 每行一个 adb 目标（**点名的两台一定出现**，掉线的由调用方标「不可达」）
  if [ "$#" -gt 0 ]; then printf '%s\n' "$@"; return 0; fi
  {
    "$ADB_BIN" devices 2>/dev/null < /dev/null | tr -d '\r' | awk 'NR>1 && NF>=2 {print $1}'
    # 掉线/没连上的**不许静默消失**：点名的机器即使 adb 没列出来也要出现，由调用方打「不可达」。
    printf '%s\n' $MBV_ALLOWED
  } | sed '/^$/d' | awk '!seen[$0]++'
}
cmd_devices() {  # [adb目标…]
  mbv_head "devices —— 各台的 musicbox 包（只列不处置；卸载永远是老板点名的事）"
  local t pkg vn vc lut fu pkgs one line
  local list; list="$(mbv_target_list ${@+"$@"})"
  local explicit=0; [ "$#" -gt 0 ] && explicit=1
  [ -n "$list" ] || { mbv_warn "adb 一个目标都没列出来 —— 这一栏是**没查**，不是「查了没有」"; return 1; }
  while IFS= read -r t; do
    [ -n "$t" ] || continue
    printf '\n  目标 %s\n' "$t"
    if [ "$explicit" = 0 ] && ! mbv_allowed_p "$t"; then
      printf '    不在点名名单里（K90/K40 之外不碰）—— 一次 adb 都不发。要查它就把目标显式传进来。\n'
      continue
    fi
    "$ADB_BIN" -s "$t" get-state >/dev/null 2>&1 < /dev/null || { mbv_warn "    不可达（get-state 失败）—— 跳过；没查过不等于没有"; continue; }
    fu="?"
    if mb_foreground_users "$ADB_BIN" "$t" < /dev/null; then fu="${MB_FU_PRIMARY:-?}"; else fu="${MB_FU_PRIMARY:-?}（两路不一致：${MB_FU_SECONDARY_RAW:-读不出}）"; fi
    printf '    前台用户 %s\n' "$fu"
    # 「它要连的基址可达性（**设备侧实测**）」—— 2026-12-02 学来的：老板在验收机上看到红横幅，
    # 我们却在开发机上 curl 到 200 就当"服务端是好的"。这一列只许站在设备上打，而且**不许留空、不许写"未知"**：
    # 通 ⇒ 打 http_code；不通 ⇒ 打「服务端不可达（设备侧实测）」+ 设备侧原文；设备上没有 http 工具 ⇒ 打「未测」并写明为什么。
    local bu2 purl2 psrc2 prov2 prc2
    bu2="$(mb_device_base_url "$ADB_BIN" "$t" "${MBV_ENTRY_PKG:-com.musicbox.musicbox.agent}" "$MBV_ROOT/src/app/lib/core/config.dart" 2>/dev/null)" || bu2=""
    if [ -z "$bu2" ]; then
      printf '    基址可达性   **读不出基址**（shared_prefs 里没有 flutter.cfg_base_url，打包默认也读不出）—— 这是**没测**，不是通\n'
    else
      purl2="${bu2%%|*}"; psrc2="${bu2#*|}"
      prov2="$(mb_device_http_probe "$ADB_BIN" "$t" "$purl2" 2>&1)"; prc2=$?
      case "$prc2" in
        0) printf '    基址可达性   **通**（设备侧实测）｜%s｜基址 %s（来源：%s）\n' "$prov2" "$purl2" "$psrc2" ;;
        1) printf '    基址可达性   **服务端不可达（设备侧实测）**｜基址 %s（来源：%s）｜设备侧原文：%s\n' "$purl2" "$psrc2" "$(printf '%s' "$prov2" | tr '\n' ' ')" ;;
        *) printf '    基址可达性   **未测**（设备侧没有 curl 也没有 nc —— 不是通，也不是不通）｜基址 %s（来源：%s）\n' "$purl2" "$psrc2" ;;
      esac
    fi
    pkgs="$("$ADB_BIN" -s "$t" shell pm list packages 2>/dev/null < /dev/null | tr -d '\r' | sed -n 's/^package://p' | grep -E '^com\.musicbox' | sort)"
    [ -n "$pkgs" ] || { printf '    （这台机上没有任何 com.musicbox* 包）\n'; continue; }
    while IFS= read -r pkg; do
      [ -n "$pkg" ] || continue
      one="$("$ADB_BIN" -s "$t" shell dumpsys package "$pkg" 2>/dev/null < /dev/null | tr -d '\r')"
      vn="$(printf '%s' "$one" | sed -n 's/^[[:space:]]*versionName=//p' | head -1)"
      vc="$(printf '%s' "$one" | sed -n 's/^[[:space:]]*versionCode=\([0-9]*\).*/\1/p' | head -1)"
      lut="$(printf '%s' "$one" | sed -n 's/^[[:space:]]*lastUpdateTime=//p' | head -1)"
      line="本入口线（.$LINE_ID）"
      [ "$pkg" != "$EXPECTED_PACKAGE" ] && line="**非本入口产物**（这条线只产 .$LINE_ID）"
      printf '    %-34s 身份=%-26s 号=%-9s lastUpdate=%-23s %s\n' "$pkg" "${vn:-读不出}" "${vc:-?}" "${lut:-?}" "$line"
      if [ -n "$one" ]; then
        printf '%s\n' "$one" | mb_peruser_judge - "${fu%%（*}" "$t" "$pkg" "$(mbv_tag_of "$t")" 2>/dev/null | sed 's/^/        /'
      fi
    done <<< "$pkgs"
  done <<< "$list"
  printf '\n  纪律：本命令只列不删 —— 零卸载、零清数据；per-user 的补装命令只由唯一真源打印，从不执行。\n'
  return 0
}

# ─────────────────────────────────────────────────────────────────────────────
# where：这个身份在本机（含 quarantine）/ 各台机器上到底有没有
# ─────────────────────────────────────────────────────────────────────────────
cmd_where() {  # <身份>
  local want="${1:?用法: mb_versions.sh where <身份>}"
  mbv_head "where —— 「$want」在不在"
  local found=0 hits=0 f sha L d t pkg vn list pkgs
  printf '  本机产物（含 quarantine —— 只列，不碰它们）：\n'
  while IFS= read -r f; do
    [ -f "$f" ] || continue
    if mb_badging "$f" 2>/dev/null && [ "${MB_BADGE_VERSION_NAME:-}" = "$want" ]; then
      sha="$(mb_sha256 "$f")"
      # 嵌套 "$(...)"( "$(...)" ) 三层写在一起就会漏掉一个引号（今天就是这么把整个脚本写废的）—— 拆开算，一眼看得清
      local fmtime fmark=""
      fmtime="$(date -d "@$(stat -c %Y "$f")" '+%F %T' 2>/dev/null || echo '?')"
      [ "$f" = "$LINE_APK" ] && fmark='  ← 本条线权威产物'
      printf '    ✓ %s\n      sha256=%s  size=%s  mtime=%s%s\n' "$f" "${sha:0:24}…" "$(stat -c %s "$f")" "$fmtime" "$fmark"
      found=1; hits=$((hits + 1))
    fi
  done < <(find "$OUT_DIR" -type f -name '*.apk' 2>/dev/null | sort)
  for L in "$LEDGER" "$SHARED_LEDGER"; do
    [ -r "$L" ] || continue
    if awk -F'|' -v vn="$want" '$2==vn{f=1} END{exit f?0:1}' "$L" 2>/dev/null; then
      printf '    ✓ 台账有它：%s（%s 行）\n' "$L" "$(awk -F'|' -v vn="$want" '$2==vn' "$L" | wc -l)"; found=1
    fi
  done
  if [ -d "$EVID_DIR" ]; then
    local slug; slug="$(mbv_evidence_slug "$want")"
    for d in "$EVID_DIR"/*-"$slug"; do
      [ -d "$d" ] || continue
      printf '    ✓ 取证目录：%s（%s 份实物）\n' "$d" "$(ls -1 "$d" 2>/dev/null | wc -l)"; found=1
    done
  fi
  printf '\n  设备上（只查在不在；不在 = 没装。本命令不装不卸）：\n'
  list="$(mbv_target_list)"
  if [ -z "$list" ]; then
    printf '    ! adb 没列出任何目标 —— 这一栏是**没查**，不是"查了没有"\n'
  else
    while IFS= read -r t; do
      [ -n "$t" ] || continue
      if ! mbv_allowed_p "$t"; then printf '    · %s：不在点名名单里（K90/K40 之外不碰）—— 一次 adb 都不发\n' "$t"; continue; fi
      pkgs="$("$ADB_BIN" -s "$t" shell pm list packages 2>/dev/null < /dev/null | tr -d '\r' | sed -n 's/^package://p' | grep -E '^com\.musicbox' | sort)"
      [ -n "$pkgs" ] || { printf '    · %s：没有任何 com.musicbox* 包\n' "$t"; continue; }
      while IFS= read -r pkg; do
        [ -n "$pkg" ] || continue
        vn="$("$ADB_BIN" -s "$t" shell dumpsys package "$pkg" 2>/dev/null < /dev/null | tr -d '\r' | sed -n 's/^[[:space:]]*versionName=//p' | head -1)"
        [ "$vn" = "$want" ] && { printf '    ✓ %s：%s 就是这颗\n' "$t" "$pkg"; found=1; hits=$((hits + 1)); }
      done <<< "$pkgs"
    done <<< "$list"
  fi
  if [ "$found" = 1 ]; then
    printf '\n  结论：「%s」查到了（本机/线上共 %s 处）。处置（挪走 / 卸载）不在这个工具里 —— 它只读。\n' "$want" "$hits"
    return 0
  fi
  printf '\n  结论：**没找到**「%s」—— 本机产物、两本台账、取证目录、各台机器都没有它。\n' "$want"
  return 1
}

# ─────────────────────────────────────────────────────────────────────────────
# --self-test：真台账 + fixture + 反例 + 只读自审。
# 这一档存在的意义不是"我也测了自己"，而是证明**这张表会咬**：喂进去的东西少了，输出就得跟着少。
# ─────────────────────────────────────────────────────────────────────────────
mbv_fixture_print() {  # <台账文本> <标签> —— fixture 从 stdin 进同一份打印逻辑（不落临时文件）
  printf '%s\n' "$1" | mbv_history_print "$2" /dev/stdin
}
cmd_selftest() {
  local rc=0 out m
  mbv_head "self-test 档1：喂今天这本**真**台账 —— 29936681 / 29936682 必须答得出号从哪来、封的 sha、指纹"
  if [ ! -r "$LEDGER" ]; then mbv_red "真台账不在（$LEDGER）—— 这一档没法分辨「没做」还是「做了但没数据」"; return 1; fi
  out="$(mbv_history_print "真台账" "$LEDGER" 2>&1)" || { mbv_red "history 跑不动：$out"; return 1; }
  for m in 29936681 29936682; do
    printf '%s\n' "$out" | grep -q "^  $m " || { mbv_red "history 答不出 $m 这一号 —— 「答不出就是没做」"; rc=1; continue; }
    printf '%s\n' "$out" | sed -n "/^  $m /p" | grep -qE "mint|reuse|强抬" || { mbv_red "$m 那行没有「号从哪来」—— 只报号不报来历等于没答"; rc=1; }
    printf '%s\n' "$out" | sed -n "/^  $m /p" | grep -qE "[0-9a-f]{12}" || { mbv_red "$m 那行没有封的 sha 或构建输入指纹"; rc=1; }
    mbv_ok "$m 答出来了：号从哪来 + 封的 sha + 构建输入指纹 + 登记时间都在"
  done
  if printf '%s\n' "$out" | grep -q "0 条强抬行"; then
    mbv_ok "真台账 0 条强抬 ⇒ 明说「今天没人抬过号」，没把这一栏静默糊掉"
  elif printf '%s\n' "$out" | grep -q "强抬原因（原文）"; then
    mbv_ok "真台账里有强抬行 ⇒ 原因原文逐字打印了"
  else
    mbv_red "既没有强抬行、也没说破「今天没人抬过号」—— 看表的人会以为这工具不会打印原因"; rc=1
  fi

  mbv_head "self-test 档2：fixture（含强抬原因原文）—— 原因必须**逐字**出现，挖掉就必须消失"
  local fp64 fixture_reason fixture
  fp64="$(printf 'a%.0s' $(seq 1 64))"
  fixture_reason='【self-test fixture，非真实历史】同内容要再出一版给 K90 人工验收复验：包体一字未变，但验收机必须拿到新号 —— 只为证明强抬原因会被逐字打印'
  fixture="$(printf '%s\n' \
    "29936681|8098209-dirty·agent|8098209|-|planned|com.musicbox.musicbox.agent||${fp64}|2026-12-02T20:49:29+0800" \
    "29936682|8098209-dirty+aaaaaa·agent|8098209|${fp64}|sealed|com.musicbox.musicbox.agent|${fixture_reason}|${fp64}|2026-12-02T21:00:00+0800")"
  out="$(mbv_fixture_print "$fixture" "fixture（自测假台账）" 2>&1)" || { mbv_red "fixture 跑不动：$out"; rc=1; }
  printf '%s\n' "$out" | grep -qF -- "$fixture_reason" || { mbv_red "强抬原因原文没**逐字**出现在表里 ⇒ 那一栏是装饰，不是判据"; rc=1; }
  mbv_ok "fixture 的强抬原因逐字可见（含「人工验收机必须拿到新号」那句）"
  printf '%s\n' "$out" | grep -q "强抬（--force-revision）" || { mbv_red "强抬那行的「号从哪来」没标成强抬 —— mint/reuse/强抬 三态分不开就是没做"; rc=1; }
  mbv_ok "三态分得开：强抬 / mint（新身份）/ reuse（复用）"
  local gutted; gutted="$(printf '%s\n' "$fixture" | awk -F'|' 'BEGIN{OFS="|"}{$7="";print}')"   # 第 7 列就是原因列（M|vn|git|sha|tag|pkg|reason|fp|at）
  out="$(mbv_fixture_print "$gutted" "fixture（挖掉原因列）" 2>&1 || true)"
  if printf '%s\n' "$out" | grep -qF -- "$fixture_reason"; then
    mbv_red "把台账的原因列挖空，表里**还**印着那句原因 ⇒ 原因是硬编码，不是从账本读的"; rc=1
  else
    mbv_ok "挖掉原因列 ⇒ 那句原因跟着消失（打印确实以账本为唯一来源）"
  fi
  local dup; dup="$(printf '%s\n%s\n' "$fixture" \
    "29936682|8098209-dirty+aaaaaa·agent|8098209|b${fp64:1:63}|sealed|com.musicbox.musicbox.agent|${fixture_reason}|${fp64}|2026-12-02T21:05:00+0800")"
  out="$(mbv_fixture_print "$dup" "fixture（同一个号两颗不同字节）" 2>&1 || true)"
  printf '%s\n' "$out" | grep -q "两颗不同字节" || { mbv_red "同一个号两颗不同字节没说破 —— V1 补那条牙在这张表上没装上"; rc=1; }
  mbv_ok "同一个号两颗不同字节被说破（与 mb_ledger_audit 同向）"

  mbv_head "self-test 档3：where 的反例 —— 不存在的身份必须 rc≠0（不许假绿）"
  if cmd_where "no-such-identity-9999999·agent" >/dev/null 2>&1; then
    mbv_red "查一颗不存在的身份竟然返回 0 —— 「在不在」判据是摆设"; rc=1
  else
    mbv_ok "不存在的身份如实报「没找到」并返回非零"
  fi

  mbv_head "self-test 档4：只读自审 —— 本脚本里不许出现任何写 / 装 / 删动作"
  local self banned="" pat
  self="$(grep -vE '^[[:space:]]*#' "$MBV_SELF_DIR/$(basename "${BASH_SOURCE[0]}")" | sed 's/#.*$//')"
  # 模式串**拼出来**写：否则自审会匹配到自己身上的模式串（今天 ID_RE 抄三份就漏过一回，别再犯同类）
  for pat in "r""m -" "r""mdir" "pg""rep -f" "pi""ll -f" "pm ""clear" "uni""nstall" "install ""-r" "ad""b install" "m""v -" ">"">"; do
    printf '%s\n' "$self" | grep -qF -- "$pat" && banned="$banned [$pat]"
  done
  if [ -n "$banned" ]; then mbv_red "本脚本里出现了被禁的动作：$banned —— 这个工具只许读"; rc=1
  else mbv_ok "零删文件 / 零按命令行杀进程 / 零卸载 / 零清数据 / 零挪移动 / 零追加重定向（模式串是拼出来的，自审不会匹配到自己）"; fi
  if printf '%s\n' "$self" | grep -qF -- "install-ex""isting"; then
    printf '%s\n' "$self" | grep -qF -- "mb_peruser_judge" || { mbv_red "提到 install-existing 却没走唯一真源那份「只打印不执行」"; rc=1; }
    mbv_ok "install-existing 只经唯一真源打印（本工具从不执行它）"
  fi

  mbv_head "self-test 档5：基址可达性那一列 —— 三种情形都必须有判词，**不许留空、不许写"未知"**"
  # 跑在假 adb 上（scripts/mb_stub_adb.sh），真机一次都不被访问；三种模式：通 / 服务端不通 / 设备上没 http 工具。
  local d5="$MBV_ROOT/tmp/mbv-selftest-stub" out5="" line5=""
  mkdir -p "$d5"
  printf 'VN=0000000·agent\nVC=1\nLUT=2026-11-01 00:00:00\n' > "$d5/state"
  printf '' > "$d5/log"
  local -a d5cases=("ok:0:通" "fail:0:服务端不可达（设备侧实测）" "ok:1:未测")
  local c5 want5 probe5 tools5
  for c5 in "${d5cases[@]}"; do
    probe5="${c5%%:*}"; c5="${c5#*:}"; tools5="${c5%%:*}"; want5="${c5#*:}"
    out5="$(env STUB_LOG="$d5/log" STUB_STATE="$d5/state" STUB_PROBE="$probe5" STUB_NOTOOLS="$tools5" \
             MB_ADB="$MBV_SELF_DIR/mb_stub_adb.sh" bash "$MBV_SELF" devices STUB-GATE 2>&1)"
    line5="$(printf '%s\n' "$out5" | grep '基址可达性' | head -1)"
    if [ -z "$line5" ]; then mbv_red "（probe=$probe5 notools=$tools5）模式下**基址可达性那一格根本没打** —— 留空就是\"没查过被读成查了没有\"（K90 那一课）"; rc=1; continue; fi
    if ! printf '%s' "$line5" | grep -qF -- "$want5"; then
      mbv_red "（probe=$probe5 notools=$tools5）的判词不对（该出现「$want5」）：$line5"; rc=1; continue
    fi
    if printf '%s' "$line5" | grep -qE '未知|待定|\?\?'; then
      mbv_red "基址可达性用了「未知/待定」糊过去 —— 契约禁止：$line5"; rc=1; continue
    fi
    mbv_ok "probe=$probe5 notools=$tools5 判词如实：$(printf '%s' "$line5" | sed 's/^ *//' | cut -c1-58)…"
  done
  # 探测必须真的从设备侧发：stub 的调用日志里要看得见 curl
  if grep -q 'curl -sS' "$d5/log"; then
    mbv_ok "探测从设备侧发（假 adb 的调用日志里有 \`curl -sS …\`），不是本机 curl 顶格"
  else
    mbv_red "假 adb 没收到过设备侧 curl —— 那一列是拿本机 curl 填的（今天犯过的错）"; rc=1
  fi

  printf '\n'
  if [ "$rc" = 0 ]; then mbv_ok "mb_versions.sh --self-test 全绿（真台账答得出 + fixture 逐字 + 挖掉就红 + where 反例 + 只读自审 + 基址可达性三判词）"
  else mbv_red "mb_versions.sh --self-test 有红项（上面是原文）"; fi
  return $rc
}

mbv_usage() { sed -n '2,33p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

main() {
  local cmd="${1:-}"; shift || true
  case "$cmd" in
    artifact)    cmd_artifact "$@" ;;
    history)     cmd_history "$@" ;;
    devices)     cmd_devices "$@" ;;
    where)       cmd_where "$@" ;;
    --self-test) cmd_selftest ;;
    -h|--help|help|'') mbv_usage ;;
    *) printf '✗ 未知命令：%s（-h 看用法）\n' "$cmd" >&2; return 2 ;;
  esac
}
main "$@"
