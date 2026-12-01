#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# scripts/mb_apk_identity.sh —— 「这颗 apk 是谁的、是哪一次构建」的单一真源
#
# 为什么单独成文件（2026-11-30 两条真事故逼出来的）：
#  ① 装包侧与构建侧必须用**同一套**判定，否则各写各的就会出现「构建侧说是我的、装包侧信了别人的」。
#     今天下午同一个 app-debug.apk 在两次拷贝之间被另一条线重编，装包侧按文件名认人 → 把别人的包装上了小米13。
#  ② `build/app/outputs/flutter-apk/app-debug.apk` 是**两条线共用**的路径。谁都可以往那儿放包，
#     所以"路径里有个 apk" 这件事本身不携带任何归属信息。归属只能从包体里读（aapt）+ 从 sidecar 里对（sha256）。
#
# 铁律（本文件里一条 rm 都没有，也不许有人以后往里加）：
#   陌生产物一律 **mv 进 quarantine 留证据**，绝不 rm。删别人的产物 = 对方只能重建才能拿回来，
#   那是我们这条线给别人造成的损失（15:02 那次 2174da99… 就是我们 rm 掉的）。
#
# 用法（当库用）：  source scripts/mb_apk_identity.sh
# 用法（当工具用）：bash scripts/mb_apk_identity.sh <verify|classify|identity|aapt-path> [参数…]
#
# 只读命令：verify / classify / identity / aapt-path —— 什么都不改，供任何一条线自查（等价 --check）。
# ─────────────────────────────────────────────────────────────────────────────

# 构建身份的形状：`<git 短哈希|unknown>-<12 位分钟戳 yyyyMMddHHmm>`（Asia/Shanghai）。
# 12 位这个数字**不许改**：端侧 lib/features/me/build_number.dart 的 _gitStamp 认的就是
# `^[0-9a-fA-F]{7,40}-\d{12}$`，改成 14 位（秒）会让屏幕上那一格被判成"没有 git 身份"（变灰、
# hasGitIdentity=false），而那个文件不在本条线的改动面里。唯一性不靠秒，靠 ledger 预留（见 mb_reserve_identity）。
MB_ID_RE='^[0-9a-fA-F]{7,40}-[0-9]{12}$|^unknown-[0-9]{12}$'
# versionCode 上界：Android 硬上限 2^31-1。Google Play 另有 2_100_000_000 的上限，
# 但本值只进 debug 变体（release 恒为 flutter.versionCode），走 adb 侧载，不碰 Play。
MB_VERSION_CODE_MAX="${MB_VERSION_CODE_MAX:-2147483647}"
MB_TZ="${MB_TZ:-Asia/Shanghai}"
# 被 source 的库也要知道仓库根在哪：`agent_build.sh` 会为了 flutter build 把 PWD 切到 src/app，
# 那时靠 `$PWD/scripts/...` 去找能力清单脚本必然找不到（找不到我把它判成红，不会装绿，但那是一次白红）。
: "${MB_PROJECT_ROOT:=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)}"
export MB_PROJECT_ROOT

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

# ── 身份推导：一次构建 = 一个"预留的分钟" ────────────────────────────────────
# 规则（写死，别处不许另算）：
#   ① 身份的唯一来源是 epoch 分钟 M（UTC 计，显示按 Asia/Shanghai），versionCode = M 本身；
#      versionName = <git 短哈希|unknown>-<M 在 Asia/Shanghai 的 yyyyMMddHHmm>。
#      ⇒ 两者同源于同一个 M，永远不可能互相打脸，且可机检：versionCode*60 == epoch(versionName 的 12 位戳)。
#   ② M 必须 **严格大于** ledger 里出现过的最大 M（见 mb_reserve_identity）。
#      于是 versionCode **严格递增**（比要求的"单调不减"更强），versionName **每次必不同** ——
#      即便同一分钟内连编、即便 NTP 把墙钟往回拨、即便 git HEAD 一字没动。
#      （今天就是栽在"同一分钟 + 同一 HEAD"上：versionName 恒为 d9a49d8-202611301416，
#        MIUI 的 PackageManager 把同版本 -r 静默跳过，adb 却照样回 Success。）
#   ③ 取不到 git ⇒ git 段退 `unknown`，**时间戳照给**，绝不因为 git 缺失而让构建没身份、更不许让构建失败。
#   溢出边界：M 现在 ≈ 2.99e7；到 MB_VERSION_CODE_MAX=2147483647 分钟是公元 6053 年，用不完。
mb_epoch_minute_now() { echo $(( $(date +%s) / 60 )); }

mb_git_short() {
  local root="$1" out=""
  command -v git >/dev/null 2>&1 || { echo unknown; return 0; }
  out="$(cd "$root" 2>/dev/null && timeout 10 git rev-parse --short HEAD 2>/dev/null | tr -d '[:space:]')" || out=""
  if printf '%s' "$out" | grep -qE '^[0-9a-fA-F]{7,40}$'; then echo "$out"; else echo unknown; fi
}

mb_stamp_of_minute() {  # epoch 分钟 → Asia/Shanghai 的 yyyyMMddHHmm
  local m="$1"
  TZ="$MB_TZ" date -d "@$(( m * 60 ))" +%Y%m%d%H%M 2>/dev/null || echo 000000000000
}
mb_minute_of_stamp() {  # 反向：yyyyMMddHHmm（Asia/Shanghai）→ epoch 分钟（机检 versionName↔versionCode 用）
  local s="$1"
  printf '%s' "$s" | grep -qE '^[0-9]{12}$' || return 1
  local d="${s:0:4}-${s:4:2}-${s:6:2} ${s:8:2}:${s:10:2}"
  local e; e="$(TZ="$MB_TZ" date -d "$d" +%s 2>/dev/null)" || return 1
  [ $(( e % 60 )) -eq 0 ] || return 1
  echo $(( e / 60 ))
}

# 读 ledger 里用过的最大 M（没有 ledger 就当 0）
mb_ledger_last_minute() {
  local ledger="$1" last=0 m
  [ -f "$ledger" ] || { echo 0; return 0; }
  while IFS='|' read -r m _rest; do
    case "$m" in (''|*[!0-9]*) continue ;; esac
    [ "$m" -gt "$last" ] && last="$m"
  done < <(grep -v '^#' "$ledger" 2>/dev/null)
  echo "$last"
}
mb_ledger_has_version() {  # ledger 里是否已出现过这个 versionName（防同分钟/回拨重号）
  local ledger="$1" vn="$2"
  [ -f "$ledger" ] && grep -qE "^[0-9]+\|${vn//./\\.}\|" "$ledger"
}

# 预留一个身份：出参 MB_BUILD_ID / MB_VERSION_CODE / MB_ID_MINUTE / MB_ID_GIT / MB_ID_BUMP
# 只算不写盘 —— 写 ledger 由 mb_ledger_record 在真正开编那一刻做（编失败也认账：号不许回收，回收就是重演今天的坑）。
mb_reserve_identity() {
  local ledger="$1" git="$2"
  local now last m vn guard=0
  now="$(mb_epoch_minute_now)"; last="$(mb_ledger_last_minute "$ledger")"
  m="$now"; [ "$last" -ge "$m" ] && m=$(( last + 1 ))
  while mb_ledger_has_version "$ledger" "${git}-$(mb_stamp_of_minute "$m")"; do
    m=$(( m + 1 )); guard=$(( guard + 1 ))
    [ "$guard" -gt 1440 ] && { echo "✗ ledger 连续 1440 分钟重号，判定 ledger 被玩坏：$ledger" >&2; return 1; }
  done
  if [ "$m" -gt "$MB_VERSION_CODE_MAX" ]; then
    echo "✗ versionCode=$m 超过上界 $MB_VERSION_CODE_MAX（2^31-1 分钟 ≈ 公元 6053 年，正常情况下撞不到）" >&2
    return 1
  fi
  MB_ID_MINUTE="$m"; MB_ID_GIT="$git"; MB_ID_BUMP=$(( m - now ))
  MB_VERSION_CODE="$m"
  MB_BUILD_ID="${git}-$(mb_stamp_of_minute "$m")"
  printf '%s' "$MB_BUILD_ID" | grep -qE "$MB_ID_RE" || {
    echo "✗ 生成的 versionName 不合形状：$MB_BUILD_ID" >&2; return 1; }
  return 0
}

# ledger 一行：M|versionName|git|sha256|-|package   （sha 先占位 '-'，出包后由 mb_ledger_seal 补一行带 sha 的）
mb_ledger_record() {
  local ledger="$1" m="$2" vn="$3" git="$4" pkg="$5" tag="${6:-planned}"
  mkdir -p "$(dirname "$ledger")" 2>/dev/null || true
  printf '%s|%s|%s|-%s|%s|%s\n' "$m" "$vn" "$git" "" "$tag" "$pkg" >> "$ledger"
}
mb_ledger_seal() {  # 出包成功后把 sha256 落到 ledger（作为"这颗包确实编出来过"的旁证）
  local ledger="$1" m="$2" vn="$3" git="$4" sha="$5" pkg="$6"
  printf '%s|%s|%s|%s|sealed|%s\n' "$m" "$vn" "$git" "$sha" "$pkg" >> "$ledger"
}

# ── sidecar：产物的自我证明 ───────────────────────────────────────────────────
# sidecar 与 apk 同目录同名 + `.manifest.json`。**六项必备**：sha256 / versionName / package / mtime / gitHead
# ＋ **capability（能力清单，2026-12-01 加的第六项）**：它回答的是老板那句
# 「智能体、复刻的能力为什么经常打包还会丢」—— 前五项只能证明"这颗包是我编的、没被人换过"，
# 证不了"这颗包带了哪些能力"。能力清单由 `scripts/verify_capability_manifest.mjs --emit` 从**构建输入**算出来
# （档位 / 工具 / skills，一律不读 UI），写进 sidecar，装包侧与闸门再拿当下的构建输入对账。
# 装包侧按它核验 —— "文件名对不上内容"（今天真发生过）从此是机检项，不是靠人盯。
MB_SIDECAR_FIELDS="sha256 versionName versionCode package mtime gitHead capability builtAt epochMinute builder apk size"

mb_sidecar_path() { echo "$1.manifest.json"; }

mb_write_sidecar() {
  local apk="$1"
  local sc; sc="$(mb_sidecar_path "$apk")"
  local json
  json="$(cat <<EOF
{
  "schema": "musicbox.apk.manifest/v1",
  "apk": "$(mb_json "$apk")",
  "size": $(stat -c %s "$apk" 2>/dev/null || echo 0),
  "sha256": "$(mb_json "${MB_SC_SHA:-}")",
  "package": "$(mb_json "${MB_SC_PACKAGE:-}")",
  "versionName": "$(mb_json "${MB_SC_VERSION_NAME:-}")",
  "versionCode": $(printf '%s' "${MB_SC_VERSION_CODE:-0}" | grep -qE '^[0-9]+$' && printf '%s' "$MB_SC_VERSION_CODE" || echo 0),
  "mtime": $(mb_mtime "$apk"),
  "mtimeIso": "$(mb_json "$(date -d "@$(mb_mtime "$apk")" '+%Y-%m-%dT%H:%M:%S%z' 2>/dev/null || echo unknown)")",
  "gitHead": "$(mb_json "${MB_SC_GIT_HEAD:-}")"$( [ -n "${MB_SC_DIRTY:-}" ] && printf ',\n  "gitDirty": "%s"' "$(mb_json "$MB_SC_DIRTY")")$( [ -n "${MB_SC_ARGS:-}" ] && printf ',\n  "argv": "%s"' "$(mb_json "$MB_SC_ARGS")"),
  "epochMinute": ${MB_SC_EPOCH_MINUTE:-0},
  "builtAt": "$(mb_json "${MB_SC_BUILT_AT:-}")",
  "builder": "$(mb_json "${MB_SC_BUILDER:-scripts/agent_build.sh}")",
  "appIdSuffix": "$(mb_json "${MB_SC_SUFFIX:-}")",
  "capability": ${MB_SC_CAPABILITY_JSON:-null},
  "capabilitySource": "$(mb_json "${MB_SC_CAPABILITY_SOURCE:-scripts/verify_capability_manifest.mjs --emit（从构建输入算，不读 UI）}")",
  "identityRule": "versionCode=epochMinute=minutesSinceUnixEpoch; versionName=gitShort-yyyyMMddHHmm(Asia/Shanghai); 同一 M 派生，恒等式 versionCode*60==epoch(versionName 戳)"
}
EOF
)"
  printf '%s\n' "$json" > "$sc" || return 1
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
  MB_OWN_VERDICT=""; MB_OWN_REASON=""; MB_OWN_PACKAGE=""; MB_OWN_VERSION_NAME=""; MB_OWN_VERSION_CODE=""
  MB_OWN_SHA=""; MB_OWN_MTIME=""; MB_OWN_MTIME_ISO=""; MB_OWN_SIDECAR=""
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
  if [ -n "$ledger" ] && ! mb_ledger_has_version "$ledger" "$MB_OWN_VERSION_NAME"; then
    MB_OWN_VERDICT="foreign"
    MB_OWN_REASON="sha/sidecar 自洽，但 ledger（$ledger）里没有这次构建的记录 —— 来路不明的同款包，按陌生处理"
    return 1
  fi
  # ④ 能力自证块（2026-12-01）：没有 capability 块的产物，前五项全对也只证明"是我编的"，
  #    没证明"带了智能体 / 复刻 / 那几把工具 / 几条技能"。裸 `flutter build` 绕过入口的产物就死在这条上。
  if [ "${MB_ALLOW_NO_CAPABILITY:-0}" != "1" ] && ! mb_sidecar_has_field "$sc" capability; then
    MB_OWN_VERDICT="foreign"
    MB_OWN_REASON="包体、sidecar、ledger 三方都对，但 sidecar 里**没有 capability 块** —— 能力无从自证（裸 flutter build 或 capability 项落地之前的旧产物）。移开留证，重新走唯一入口出包；确认知道自己在干什么才用 MB_ALLOW_NO_CAPABILITY=1"
    return 1
  fi
  MB_OWN_VERDICT="ours"
  MB_OWN_REASON="package/versionName 实况 == sidecar == ledger，且 sidecar 带能力自证块 —— 五方一致"
  if [ "${MB_ALLOW_NO_CAPABILITY:-0}" = "1" ] && ! mb_sidecar_has_field "$sc" capability; then
    MB_OWN_REASON="package/versionName 实况 == sidecar == ledger，但 capability 块被 MB_ALLOW_NO_CAPABILITY=1 放行掉了 —— 这一颗的能力**没验过**（是「没查」，不是「查过是绿的」），装上去之前自己心里要有数"
  fi
  return 0
}

# 审计 ledger 的单调性：M 必须**严格递增**、versionName 不许重号、每条的 12 位戳必须能解回自己的 M。
# 这是"构建号随 HEAD 推进"的**机检证据**（今天下午靠人眼盯 lastUpdateTime 是盯不出来的）。
# 同一次构建在 ledger 里有两行：`planned`（预留那一刻）与 `sealed`（出包成功补的 sha）—— 同一个 M 的
# 两行算**一次**构建，不能当成重号。只有 planned 没有 sealed = 那次构建没出包（失败），照样占号不许回收。
# 返回 0=单调性成立；1=发现倒退/重号/戳号不符
mb_ledger_audit() {
  local ledger="$1"
  if [ ! -f "$ledger" ]; then echo "· ledger 还没有（$ledger 不存在）—— 还没通过本脚本构建过"; return 0; fi
  local bad=0 rows=0 builds=0
  local -a M_LIST=()
  local -A M_VN=() M_GIT=() M_SHA=() M_SEALED=()
  local m vn git sha tag pkg
  while IFS='|' read -r m vn git sha tag pkg; do
    case "$m" in (''|'#'*|*[!0-9]*) continue ;; esac
    rows=$(( rows + 1 ))
    if [ -n "${M_VN[$m]:-}" ] && [ "${M_VN[$m]}" != "$vn" ]; then
      echo "  ✗ 同一个 M=$m 登记了两个 versionName（${M_VN[$m]} / $vn）—— 号与串不同源，一定是有人在别处另算了身份"
      bad=1
    fi
    M_VN[$m]="$vn"; M_GIT[$m]="${git:-?}"; M_SEALED[$m]="$([ "${tag:-}" = sealed ] && echo 1 || echo "${M_SEALED[$m]:-0}")"
    [ -n "${sha:-}" ] && [ "${sha:-}" != "-" ] && M_SHA[$m]="$sha"
    case " ${M_LIST[*]-} " in *" $m "*) ;; *) M_LIST+=("$m") ;; esac
  done < <(grep -v '^#' "$ledger" 2>/dev/null)
  local prev_m=-1 prev_vn="" m2 stamp
  printf '  %-11s %-24s %-9s %-9s %s\n' "epoch分钟" "versionName" "git" "出包" "sha256(前 12)"
  for m in "${M_LIST[@]:-}"; do
    [ -n "$m" ] || continue
    builds=$(( builds + 1 ))
    vn="${M_VN[$m]}"; stamp="${vn#*-}"
    if [ "$m" -le "$prev_m" ]; then
      echo "  ✗ M=$m 没有严格大于上一轮 $prev_m —— versionCode 会倒退（今天中午的病：同版本 -r 被静默跳过）"; bad=1
    fi
    if [ -n "$prev_vn" ] && [ "$vn" = "$prev_vn" ]; then
      echo "  ✗ versionName 重号：$vn 出现了不止一次"; bad=1
    fi
    if m2="$(mb_minute_of_stamp "$stamp")"; then
      [ "$m2" = "$m" ] || { echo "  ✗ $vn 的 12 位戳解出 M=$m2，与登记的 M=$m 不符"; bad=1; }
    else
      echo "  ✗ $vn 的 12 位戳解不出时刻（应为 yyyyMMddHHmm，Asia/Shanghai）"; bad=1
    fi
    local ssha="${M_SHA[$m]-}"
    printf '  %-11s %-24s %-9s %-9s %s\n' "$m" "$vn" "${M_GIT[$m]-?}" \
      "$([ "${M_SEALED[$m]:-0}" = 1 ] && echo "已出包" || echo "未出包")" "${ssha:0:12}"
    prev_m="$m"; prev_vn="$vn"
  done
  echo "  （$rows 行 / $builds 次构建；M 严格递增 ⇒ versionCode 单调不减（实际严格递增），versionName 每轮必不同）"
  return "$bad"
}

# ── 互斥：同一条共用产物路径上，同一时刻只许有一条线在编 ─────────────────────
# 15:02 那次"别人往共用路径放了颗包、被我们的构建按设计删掉"的根因之一就是**并发**：
# 两条线同时写 build/app/outputs/flutter-apk/app-debug.apk。reserve 也可能被并发打穿
# （两个进程都看到同一个最大 M → 编出同一个 versionName → 又被 PackageManager 跳过）。
# 只用 mkdir 原子性 + pid 文件（老板的规矩：**杀进程只许 pid 文件，永远不许 pgrep -f/pkill -f**；
# 这里更不杀，只让路 —— 撞锁的人自己退，谁也不动谁）。
mb_lock() {  # <lockdir> [ttl秒] ；返回 0=拿到锁（必须配对 mb_unlock）
  local lockdir="$1" ttl="${2:-1800}" now owner since
  mkdir -p "$(dirname "$lockdir")" 2>/dev/null || true
  if mkdir "$lockdir" 2>/dev/null; then
    printf 'pid=%s\nstarted=%s\nwho=%s\n' "$$" "$(date '+%Y-%m-%dT%H:%M:%S%z')" "${MB_SC_BUILDER:-agent_build}" > "$lockdir/owner" 2>/dev/null
    MB_LOCK_DIR="$lockdir"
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
    MB_LOCK_DIR="$lockdir"
    return 0
  fi
  echo "✗ 另一个构建正占着共用产物路径的锁：$lockdir（${owner:-无 owner 文件}）" >&2
  echo "  本脚本**不会去杀它**（只让路）。等它编完再来，或让持有者自己收工；锁超过 ${ttl}s 未动才会被当残留接管。" >&2
  return 1
}
mb_unlock() { [ -n "${MB_LOCK_DIR:-}" ] && { unlink "$MB_LOCK_DIR/owner" 2>/dev/null || true; rmdir "$MB_LOCK_DIR" 2>/dev/null || true; MB_LOCK_DIR=""; }; return 0; }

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
      local root="${1:-$PWD}"
      echo "git=$(mb_git_short "$root")"
      echo "epochMinute=$(mb_epoch_minute_now)"
      echo "versionName 预览=$(mb_git_short "$root")-$(mb_stamp_of_minute "$(mb_epoch_minute_now)")"
      echo "versionCode 预览=$(mb_epoch_minute_now)（= epoch 分钟，上界 $MB_VERSION_CODE_MAX）"
      ;;
    classify|verify)
      local apk="${1:?用法: mb_apk_identity.sh <classify|verify> <apk> [期望包名] [ledger]}"; shift || true
      local expect="${1:-com.musicbox.musicbox.agent}"; shift || true
      local ledger="${1:-}"; [ "${1:-}" = "--" ] && ledger="${2:-}"
      mb_classify "$apk" "$expect" "$ledger"; local rc=$?
      printf 'apk          : %s\n' "$apk"
      printf 'size/mtime   : %s bytes / %s\n' "$(stat -c %s "$apk" 2>/dev/null || echo '?')" "${MB_OWN_MTIME_ISO:-?}"
      printf 'sha256       : %s\n' "${MB_OWN_SHA:-?}"
      printf 'aapt package : %s\n' "${MB_OWN_PACKAGE:-?}"
      printf 'aapt version : %s (versionCode=%s)\n' "${MB_OWN_VERSION_NAME:-?}" "${MB_OWN_VERSION_CODE:-?}"
      printf '期望包名     : %s\n' "$expect"
      printf '归属         : %s\n' "${MB_OWN_VERDICT:-?}"
      printf '依据         : %s\n' "${MB_OWN_REASON:-}"
      if [ -n "${MB_OWN_SIDECAR:-}" ] && [ -f "$MB_OWN_SIDECAR" ]; then
        printf 'sidecar      : %s\n' "$MB_OWN_SIDECAR"
        sed 's/^/    /' "$MB_OWN_SIDECAR"
      fi
      [ "$cmd" = verify ] && { [ "$rc" -eq 0 ] && echo "✓ 可装：包体、sidecar、ledger 三方一致" || { echo "✗ 不可装（rc=$rc）—— 装之前按它核验，别看文件名"; }; }
      return "$rc"
      ;;
    ""|-h|--help|help)
      sed -n '1,30p' "${BASH_SOURCE[0]}"
      echo "命令：aapt-path | identity [repo] | classify <apk> [期望包名] [ledger] | verify <apk> [期望包名] [ledger]"
      ;;
    *) echo "✗ 未知命令：$cmd（--help 看用法）" >&2; return 2 ;;
  esac
}

# 只有被直接执行时才跑 CLI；被 source 时只定义函数
if [ "${BASH_SOURCE[0]}" = "$0" ]; then mb_cli "$@"; fi
