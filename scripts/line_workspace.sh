#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# scripts/line_workspace.sh —— 「一条线一个工作区」的工具（2026-12-01 老板拍板）
#
# 为什么要有它（今天的四笔账，全出在"两条线共用同一个 checkout、共用同一份 app-debug.apk"）：
#   ① 15:02 别人放在共用产物路径上的产物被我方脚本 `rm`（对方只能重建）；
#   ② 我方把一颗比 HEAD 旧 40 分钟的 app-debug.apk 装上了机；
#   ③ 同一颗 app-debug.apk 在我方**两次拷贝之间**被另一条线重编 ⇒ 装到机上的是缺我方这轮代码的包（"能力丢了"的真身）；
#   ④ 又一例：构建前把外来产物扫进 quarantine/（处置对，但它本来就不该和我们抢同一个文件名）。
# 第一层（产物离开共用路径）由 scripts/agent_build.sh 的 line-scoped 权威目录管住了；
# 这一层把"别在同一个 checkout 里跟别人编"变成照做得出来的动作：给那条线开一个 `git worktree`。
#
# 纪律（本文件里**没有一条 rm、没有 git worktree remove、不碰任何不是我建的目录**）：
#   · 只准备环境：建 worktree + 补缺失的 local.properties（cp，已存在绝不覆盖）。
#   · **不构建、不装、不删、不清理**；`flutter pub get` / `flutter build` 一律只打印给人自己跑。
#   · 同名工作区已存在 ⇒ **拒绝并说明**，绝不覆盖、绝不接管。
#   · 不碰别的线正在用的目录，不 `git worktree remove` 别人的，不 prune（prune 会动别人的账）。
#   · 不碰设备（本文件里一条 adb 都没有）。
#
# 用法：
#   bash scripts/line_workspace.sh ensure <lineId>     # 给那条线准备独立工作区 ../musicbox-<lineId>
#   bash scripts/line_workspace.sh list               # git worktree list 原文 + 每条线该在哪构建、产物在哪
#   bash scripts/line_workspace.sh paths <lineId>     # 只读：打印那条线的工作区与权威产物路径
#
# 环境变量：
#   MB_WORKSPACE_PARENT=/data/workspaces   工作区放哪儿（缺省 = 本 checkout 的父目录）
#   MB_WORKTREE_DETACHED=1                 用 detached HEAD 开 worktree（默认开/用 line/<lineId> 分支）
#   MB_GIT_TIMEOUT=120                     git 命令的超时秒数
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# 路径与 lineId 的规范由 mb_apk_identity.sh 单点定义（那边是权威产物的真源），这里复用，不另拼字符串。
# shellcheck source=mb_apk_identity.sh
source "$(dirname "${BASH_SOURCE[0]}")/mb_apk_identity.sh"
export MB_PROJECT_ROOT="$ROOT"

log() { printf '%s\n' "$*"; }
die() { printf '✗ %s\n' "${1:-失败}" >&2; exit "${2:-1}"; }
GT="timeout ${MB_GIT_TIMEOUT:-120}"

cmd="${1:-}"; shift || true
case "$cmd" in
  ensure|list|paths) : ;;
  ''|-h|--help|help) sed -n '1,40p' "${BASH_SOURCE[0]}"; exit 0 ;;
  *) die "未知命令：$cmd（--help 看用法）" 2 ;;
esac

command -v git >/dev/null 2>&1 || die "没有 git" 2
[ -d "$ROOT/.git" ] || [ -f "$ROOT/.git" ] || die "$ROOT 不是 git 仓库（本脚本只给 MusicBox 这条线开工作区）" 2

LINE_ID=""
if [ "$cmd" != list ]; then
  LINE_ID="$(mb_valid_line_id "${1:-}")" || die "lineId 非法（'${1:-}'）：只许 字母/数字 开头 + 字母/数字/._- ，长 1–32；不许 . .. / 空格" 2
fi

# ── 只读：git worktree list 原文 ─────────────────────────────────────────────
print_worktrees() {
  log "· git worktree list（原文）："
  $GT git -C "$ROOT" worktree list | sed 's/^/    /' || die "git worktree list 失败" 1
}

# 已注册的 worktree 路径清单（-z 安全：路径带空格也不炸）
registered_worktrees() {
  $GT git -C "$ROOT" worktree list --porcelain 2>/dev/null \
    | sed -n 's/^worktree //p'
}

if [ "$cmd" = list ]; then
  print_worktrees
  log ""
  log "· 每条线的产物位置（权威 = line-scoped；共用落地区上那颗永远不是要装的那颗）："
  while IFS= read -r wt; do
    [ -n "$wt" ] || continue
    log "    工作区 $wt"
    log "      权威产物 <ws>/src/app/build/app/outputs/flutter-apk/<lineId>/app-debug.apk"
    log "      scratch  <ws>/src/app/build/app/outputs/flutter-apk/app-debug.apk（gradle 落地区，共用，只许 mv 走不许当产物）"
  done < <(registered_worktrees)
  exit 0
fi

if [ "$cmd" = paths ]; then
  DEST_PATH="${MB_WORKSPACE_PARENT:-$(dirname "$ROOT")}/musicbox-$LINE_ID"
  log "· 线 $LINE_ID 的约定（只读，什么都没改）："
  log "  工作区（以后只在这里构建）：$DEST_PATH"
  log "  唯一入口： cd $DEST_PATH && MB_LINE_ID=$LINE_ID bash scripts/agent_build.sh"
  MB_PROJECT_ROOT="$DEST_PATH" MB_LINE_ID="$LINE_ID" mb_print_paths "  产物（在那个目录里）："
  exit 0
fi

# ── ensure：给这条线准备独立工作区 ───────────────────────────────────────────
PARENT="${MB_WORKSPACE_PARENT:-$(dirname "$ROOT")}"
[ -d "$PARENT" ] || die "父目录不存在：$PARENT（要换个地方放就设 MB_WORKSPACE_PARENT）" 2
PARENT="$(cd "$PARENT" && pwd)"
DEST="$PARENT/musicbox-$LINE_ID"

# 0) 自我约束：本 checkout 与目标目录不能互相包含（在仓库里面开仓库 = 又一层共用，白干）
case "$DEST" in
  "$ROOT"|"$ROOT"/*) die "目标 $DEST 落在本 checkout 里面 —— 那样等于没分开，换个 MB_WORKSPACE_PARENT" 2 ;;
esac
case "$ROOT" in
  "$DEST"/*) die "本 checkout $ROOT 落在目标 $DEST 里面，拒绝嵌套" 2 ;;
esac

# 1) 别人正在操作 git 时不插队（worktree add 会短暂取索引锁；撞上了让它自己跑完再来）
if [ -e "$ROOT/.git/index.lock" ] || [ -e "$ROOT/.git/worktrees" -a -e "$ROOT/.git/worktrees/index.lock" ]; then
  die "本仓库正有 git 操作在跑（索引锁存在：.git/index.lock）—— 不插队，等它跑完再 ensure" 1
fi

# 2) 已注册？⇒ 幂等报告，**不做任何写操作**
if registered_worktrees | grep -qxF -- "$DEST"; then
  log "✓ 线 $LINE_ID 的工作区已注册（本次**没有写任何东西**，直接用它）：$DEST"
  print_worktrees
  log ""
  log "· 这条线（$LINE_ID）以后只在 $DEST 里构建。"
  log "  唯一入口： cd $DEST && MB_LINE_ID=$LINE_ID bash scripts/agent_build.sh"
  log "  权威产物： $DEST/src/app/build/app/outputs/flutter-apk/$LINE_ID/app-debug.apk"
  exit 0
fi

# 3) 目录存在但不是我们的 worktree ⇒ 拒绝（可能是别人的工程 / 另一台机的挂载点 / 手抄的副本）
if [ -e "$DEST" ]; then
  log "✗ 目标目录已存在，而它**不是**本仓库注册的工作区：$DEST —— 拒绝覆盖，本脚本不会往里写、更不会删。"
  printf '  它现在的内容（前 12 项，只读）：\n' >&2
  ls -1 -- "$DEST" 2>/dev/null | head -12 | sed 's/^/    /' >&2 || true
  printf '  怎么办（由**人**决定，不由脚本决定）：\n' >&2
  printf '    · 那条线换个 lineId 再来：bash scripts/line_workspace.sh ensure <别的id>\n' >&2
  printf '    · 或者确认这目录确实是要复用的工作区后，自己执行 git worktree add（本脚本不代做覆盖类操作）\n' >&2
  printf '    · 或者你确认它该清掉 —— 也请**自己**看完再动手；本工具永不 rm、永不 git worktree remove 别人的东西\n' >&2
  exit 1
fi

# 4) 建工作区：优先用 line/<lineId> 分支（一条线一条分支，跟"一条线一个包名/一个产物目录"对齐）
BRANCH="line/$LINE_ID"
if [ "${MB_WORKTREE_DETACHED:-0}" = "1" ]; then
  log "· MB_WORKTREE_DETACHED=1 ⇒ 用 detached HEAD 开（不留分支，事后自己决定往哪儿合）"
  $GT git -C "$ROOT" worktree add --detach "$DEST" HEAD || die "git worktree add --detach 失败：$DEST" 1
elif $GT git -C "$ROOT" show-ref --verify --quiet "refs/heads/$BRANCH"; then
  log "· 分支 $BRANCH 已存在 ⇒ 直接把它检出到新工作区（不重建、不覆盖）"
  $GT git -C "$ROOT" worktree add "$DEST" "$BRANCH" || die "git worktree add 失败：$DEST（分支 $BRANCH）" 1
else
  log "· 新建分支 $BRANCH（从当前 HEAD）并检出到 $DEST（**不提交任何东西**，只建分支引用）"
  $GT git -C "$ROOT" worktree add -b "$BRANCH" "$DEST" HEAD || die "git worktree add -b 失败：$DEST" 1
fi
[ -d "$DEST" ] || die "git worktree add 报了成功但目录不在：$DEST" 1

# 5) 补环境：只补**缺失**的文件（cp，已存在绝不覆盖），一次都不写进别的线在用的目录
SEEDED=0
seed_if_absent() {  # <相对路径> <说明>
  local rel="$1" why="$2"
  [ -f "$ROOT/$rel" ] || { log "  · 主检出里没有 $rel，跳过（新工作区里得自己造一份）"; return 0; }
  if [ -e "$DEST/$rel" ]; then log "  · 已存在，不动：$rel"; return 0; fi
  mkdir -p "$(dirname "$DEST/$rel")"
  cp -p -- "$ROOT/$rel" "$DEST/$rel" || { log "  ! 复制失败：$rel（不硬来，给你手工命令）"; return 0; }
  log "  · 复制过去（本机绝对路径，不含凭据）：$rel  ← $why"
  SEEDED=1
}
log "· 补缺失的构建环境（只 cp 我这边没有的，已存在的一律不动）："
seed_if_absent "src/app/android/local.properties" "gradle 靠它找 flutter.sdk / sdk.dir（已 gitignore，新工作区必然没有）"

print_worktrees

# 6) 结论 + "指得了 / 指不了" 两张清单（照做就行，别猜）
log ""
log "──────────────────────────────────────────────────────────────────────────"
log "结论：**这条线（$LINE_ID）以后只在 $DEST 里构建**，不再进 $ROOT 编。"
log "  唯一入口：cd $DEST && MB_LINE_ID=$LINE_ID bash scripts/agent_build.sh"
log "  权威产物（只认这颗）：$DEST/src/app/build/app/outputs/flutter-apk/$LINE_ID/app-debug.apk"
log "  共用落地区（不是要装的那颗）：$DEST/src/app/build/app/outputs/flutter-apk/app-debug.apk"
log "  包名沿用这条线固定的 com.musicbox.musicbox.<后缀>，**不造 .agN 变体**（见 CONTRACTS.md）"
log ""
log "· 能指的缓存（不用另建，直接复用全局的，冷启动不加倍）："
log "    PUB_CACHE          缺省 ~/.pub-cache —— 共享，别设成每线一份"
log "    GRADLE_USER_HOME   缺省 ~/.gradle —— 共享；gradle 自己有文件锁，两条线并发编会排队不互踩"
log "    flutter SDK        local.properties 里是绝对路径（$([ -f "$DEST/src/app/android/local.properties" ] && grep -h '^flutter.sdk=' "$DEST/src/app/android/local.properties" || echo '未 seeded')）—— 跨工作区照样有效"
log "    构建目录           src/app/android/build.gradle:8 的 rootProject.buildDir = ../build 是**仓库内相对路径**"
log "                       ⇒ 每个工作区天然各一份 src/app/build，不互抢（这也是能开 worktree 的前提）"
log ""
log "· 指不了的（**每个工作区各自一份，第一次要自己准备**，本脚本不代做，也不许拿别人的盖）："
log "    1) Dart 包解析：cd $DEST/src/app && flutter pub get        # 生成 .dart_tool/（gitignore，worktree 里必然没有）"
log "    2) 服务端运行时数据：var/（sqlite、上传物、日志）不在仓里 ⇒ 起服时给独立根："
log "         MB_VAR_ROOT=$DEST/var MB_PORT=<别的端口> node src/server/index.js"
log "    3) 本机私密配置：etc/*.env 已 gitignore，**不复制**（含口令/token）。要跑服务端请你自己按 deploy/*/spark.env.example 造一份。"
log "    4) 设备：一台机同一时刻只该有一条线在装包 —— 装包前先跟设备的主人打招呼（本脚本不碰 adb）。"
log ""
log "（本次只准备了环境：没构建、没装、没删、没动别的线在用的目录。$([ "$SEEDED" = 1 ] && echo '只 cp 了缺失的 local.properties。' || echo '什么都没写。')）"
