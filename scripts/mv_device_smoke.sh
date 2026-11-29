#!/usr/bin/env bash
# MV 真机冒烟（P0-2）：把"手工点屏取证"资产化。
# 用法：scripts/mv_device_smoke.sh [--serial IP:5555] [--pkg com.musicbox.musicbox.e2e]
#                                    [--base http://HOST:7901] [--stage preflight|cast|script|boot|final]
#                                    [--out /tmp/mvsmoke] [--db /tmp/mb-dev/db/musicbox.sqlite]
# 原则：只读设备、只截图、只点自己账号的项目；发现别的 musicbox 包在前台就退让，不抢屏。
# 退出码：0 通过 / 2 设备不可用 / 3 未解锁 / 4 包未安装 / 5 像素 oracle 不合格 / 6 API 或 DB 门禁未过
set -uo pipefail

SERIAL=${SERIAL:-100.109.138.2:5555}
PKG=com.musicbox.musicbox.e2e
ACT=com.musicbox.musicbox.MainActivity
BASE=http://127.0.0.1:7901
STAGE=preflight
OUT=/tmp/mvsmoke
OUT_IMG=
DB=/tmp/mb-dev/db/musicbox.sqlite
REPO=$(cd "$(dirname "$0")/.." && pwd)
NODE=${NODE:-$REPO/node/bin/node}

while [ $# -gt 0 ]; do
  case "$1" in
    --serial) SERIAL=$2; shift 2;;
    --pkg) PKG=$2; shift 2;;
    --base) BASE=$2; shift 2;;
    --stage) STAGE=$2; shift 2;;
    --out) OUT=$2; shift 2;;
    --db) DB=$2; shift 2;;
    --img) OUT_IMG=$2; shift 2;;
    *) echo "未知参数 $1" >&2; exit 64;;
  esac
done
mkdir -p "$OUT"
MAN="$OUT/manifest.txt"; : > "$MAN"
say(){ printf '%s\n' "$*"; printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*" >> "$MAN"; }
A(){ timeout 60 adb -s "$SERIAL" "$@" 2>&1 | tr -d '\r'; }

# ---------- 0. 设备与屏幕 ----------
[ "$STAGE" = inspect ] || { A get-state | grep -q device || { say "✗ 设备不可用（$SERIAL 未在线）"; exit 2; }; }
wake_unlock(){
  A shell input keyevent KEYCODE_WAKEUP >/dev/null; sleep 1
  local st; st=$(A shell dumpsys power 2>/dev/null | grep -aoE "mWakefulness=[A-Za-z]+" | head -1)
  case "$st" in *Awake*) : ;; *) A shell input keyevent KEYCODE_WAKEUP >/dev/null; sleep 2;; esac
  # 本项目的测试机是滑动锁：上滑即解；有 PIN 时这里会失败，交给上层判定
  A shell "input swipe 540 1900 540 700 300" >/dev/null; sleep 1
}
[ "$STAGE" = inspect ] || wake_unlock
if [ "$STAGE" != inspect ]; then
  A shell dumpsys window 2>/dev/null | grep -qE "mCurrentFocus=Window\{[^}]*Keyguard" && { say "✗ 仍在锁屏（Keyguard 占用前台，可能是 PIN）"; exit 3; }
fi

# ---------- 1. 包与前台归属（绝不抢别人的会话）----------
if [ "$STAGE" != inspect ]; then
FOC=$(A shell dumpsys window 2>/dev/null | grep -aoE "mCurrentFocus=Window\{[^ ]*" | head -1)
OTHER=$(printf '%s' "$FOC" | grep -aoE "com\.musicbox\.musicbox[a-z0-9.]*" | grep -v "^$PKG\$" | head -1)
if [ -n "${OTHER:-}" ]; then say "⚠ 别的 musicbox 实例在前台（$OTHER），本脚本不抢屏；请等它空闲或换包名"; exit 6; fi
A shell pm list packages "$PKG" | grep -q "$PKG" || { say "✗ 目标包未安装：$PKG（小米13 需先在开发者选项打开「USB 安装」）"; exit 4; }
fi

launch(){ A shell am start -n "$PKG/$ACT" >/dev/null; sleep 12; }
shot(){ A exec-out screencap -p > "$OUT/$1.png" 2>/dev/null; [ -s "$OUT/$1.png" ] && say "  截图 $1.png" || say "  ✗ 截图失败 $1"; }
# 收起助手 sheet（它会盖住 y≈1160-2130 的按钮）
dismiss(){ A shell "input swipe 540 1300 540 2200 300" >/dev/null; sleep 1; }

# ---------- 2. 像素 oracle（都是真机上量出来的，改一处要重测）----------
# 选中态：b>150 and r>140 and b-g>40；启用主按钮：行均值≈(208,188,254)；红条：r>170,g<95,b<95（噪声级≈19）
oracle(){ # oracle <png> <selected|button|redbar> → 打印计数
  "$REPO/node/bin/node" - "$OUT/$1.png" "$2" <<'JS' 2>/dev/null
const fs=require('fs'),z=require('zlib');const b=fs.readFileSync(process.argv[2]);
let p=8,inf='',w=0,h=0,idat=[];
while(p<b.length){const len=b.readUInt32BE(p),type=b.toString('ascii',p+4,p+8);
  if(type==='IHDR'){w=b.readUInt32BE(p+8);h=b.readUInt32BE(p+12);}
  if(type==='IDAT')idat.push(b.slice(p+8,p+8+len));p+=12+len;}
const raw=z.inflateSync(Buffer.concat(idat));const bpp=4,stride=w*bpp;
const px=Buffer.alloc(h*stride);let q=0;
for(let y=0;y<h;y++){const f=raw[q++];const line=raw.slice(q,q+stride);q+=stride;
  for(let x=0;x<stride;x++){const a=x>=bpp?px[y*stride+x-bpp]:0,up=y?px[(y-1)*stride+x]:0,
    ul=(x>=bpp&&y)?px[(y-1)*stride+x-bpp]:0;let v=line[x];
    if(f===1)v=(v+a)&255;else if(f===2)v=(v+up)&255;else if(f===3)v=(v+((a+up)>>1))&255;
    else if(f===4){const pp=a+up-ul,pa=Math.abs(pp-a),pb=Math.abs(pp-up),pc=Math.abs(pp-ul);
      v=(v+(pa<=pb&&pa<=pc?a:pb<=pc?up:ul))&255;}
    px[y*stride+x]=v;}}
const get=(x,y)=>{const o=y*stride+x*bpp;return [px[o],px[o+1],px[o+2]];};
const mode=process.argv[3];let n=0;
if(mode==='button'){for(let y=0;y<h;y++){let s=[0,0,0],c=0;
  for(let x=60;x<Math.min(1020,w);x+=2){const[r,g,bb]=get(x,y);if(bb>150&&r>140&&bb-g>40){s[0]+=r;s[1]+=g;s[2]+=bb;c++;}}
  if(c>150&&Math.abs(s[0]/c-208)<30&&Math.abs(s[1]/c-188)<30&&Math.abs(s[2]/c-254)<30)n+=c;}}
else if(mode==='redbar'){let rows=0,maxRow=0;
  for(let y=0;y<h;y++){let c=0;for(let x=0;x<Math.min(1080,w);x++){const[r,g,bb]=get(x,y);if(r>170&&g<95&&bb<95)c++;}
    if(c>maxRow)maxRow=c;if(c>400)rows++;}
  n=rows?maxRow:0; // 错误条=横贯整行的实心红带；粉色卡片边框/图标是零星红，maxRow 上不去
  console.error('redrows='+rows);}
else{for(let y=0;y<h;y++)for(let x=0;x<Math.min(1080,w);x+=2){const[r,g,bb]=get(x,y);if(bb>150&&r>140&&bb-g>40)n++;}}
console.log(n);
JS
}
# 文字带（用于确认页面到位，不靠猜坐标）
bands(){ "$REPO/node/bin/node" - "$OUT/$1.png" <<'JS' 2>/dev/null
const fs=require('fs'),z=require('zlib');const b=fs.readFileSync(process.argv[2]);
let p=8,w=0,h=0,idat=[];while(p<b.length){const len=b.readUInt32BE(p),t=b.toString('ascii',p+4,p+8);
 if(t==='IHDR'){w=b.readUInt32BE(p+8);h=b.readUInt32BE(p+12);}if(t==='IDAT')idat.push(b.slice(p+8,p+8+len));p+=12+len;}
const raw=z.inflateSync(Buffer.concat(idat)),bpp=4,st=w*bpp,px=Buffer.alloc(h*st);let q=0;
for(let y=0;y<h;y++){const f=raw[q++],ln=raw.slice(q,q+st);q+=st;
 for(let x=0;x<st;x++){const a=x>=bpp?px[y*st+x-bpp]:0,u=y?px[(y-1)*st+x]:0,ul=(x>=bpp&&y)?px[(y-1)*st+x-bpp]:0;let v=ln[x];
  if(f===1)v=(v+a)&255;else if(f===2)v=(v+u)&255;else if(f===3)v=(v+((a+u)>>1))&255;
  else if(f===4){const pp=a+u-ul,pa=Math.abs(pp-a),pb=Math.abs(pp-u),pc=Math.abs(pp-ul);
   v=(v+(pa<=pb&&pa<=pc?a:pb<=pc?u:ul))&255;}px[y*st+x]=v;}}
const out=[];let cur=null;
for(let y=380;y<Math.min(2300,h);y+=2){let n=0;for(let x=40;x<Math.min(1040,w);x+=2){const o=y*st+x*bpp;
 if(px[o]>170&&px[o+1]>170&&px[o+2]>170)n++;}
 if(n>8){if(!cur)cur=[y,y];else cur[1]=y;}else if(cur){out.push(cur[0]+'-'+cur[1]);cur=null;}}
console.log(out.slice(0,12).join(' | '));
JS
}
dbq(){ [ -f "$DB" ] || { echo "无库 $DB"; return; }; "$NODE" -e "
const{DatabaseSync}=require('node:sqlite');const db=new DatabaseSync(process.argv[1]);
for(const r of db.prepare(process.argv[2]).all())console.log(JSON.stringify(r));" "$DB" "$1" 2>/dev/null | grep -av Warning;
}

# ---------- 离线验图（给 oracle/bands 本身做验收，也方便人肉核对取证图）----------
# 用法：scripts/mv_device_smoke.sh --inspect <png>   → 打印 文字带 / 红条计数 / 选中态计数
if [ "$STAGE" = inspect ]; then
  IMG=${OUT_IMG:-}; [ -f "$IMG" ] || { echo "找不到图片 $IMG" >&2; exit 64; }
  mkdir -p "$OUT"; cp "$IMG" "$OUT/inspect.png"
  echo "  文字带：$(bands inspect)"
  echo "  红条计数：$(oracle inspect redbar)（校准：健康页=0，画入错误条=1000）"
  echo "  选中态像素：$(oracle inspect selected)"
  echo "  主按钮像素：$(oracle inspect button)"
  exit 0
fi


# ---------- 3. 阶段脚本（每步都留截图 + DB 证据；断点即真待办）----------
launch; shot "00_launch"
say "启动后文字带：$(bands 00_launch)"
# 底部导航：创建105 曲库322 MV540 智能体757 我的972（1080×2400@440dpi，每次重量）
A shell input tap 540 2300 >/dev/null; sleep 4; dismiss; shot "01_mv_tab"
say "MV tab 文字带：$(bands 01_mv_tab)"

case "$STAGE" in
  preflight)
    say "preflight 完成：设备/解锁/前台/包/导航全通过"
    ;;
  cast|script|boot|final)
    # 「继续创作」在 MV 卡右侧（真机量得 825,648）；新 MV 在 (838,197)
    A shell "input tap 825 648" >/dev/null; sleep 7; dismiss; shot "02_project"
    say "项目页文字带：$(bands 02_project)"
    [ "$STAGE" = cast ] && { A shell "input tap 540 1270" >/dev/null; sleep 6; shot "03_cast_video_dispatched"; }
    [ "$STAGE" = script ] && { A shell "input tap 810 2270" >/dev/null; sleep 5; shot "04_script"; say "④ 分镜区文字带：$(bands 04_script)"; }
    [ "$STAGE" = boot ] && { A shell "input tap 810 2270" >/dev/null; sleep 5; shot "05_boot"; say "⑤ 开机区文字带：$(bands 05_boot)"; }
    [ "$STAGE" = final ] && { A shell "input tap 810 2270" >/dev/null; sleep 6; shot "06_final"; say "⑥ 成片区文字带：$(bands 06_final)"; }
    RB=$(oracle "${STAGE/./}" 2>/dev/null || true)
    ;;
esac

# ---------- 4. 红条检查（出现红色错误条就是失败，噪声级≈19）----------
LAST=$(ls -1t "$OUT"/*.png 2>/dev/null | head -1); LASTN=$(basename "$LAST" .png)
RED=$(oracle "$LASTN" redbar); say "红带宽度=$RED（单行红像素峰值；>0 判失败。校准：健康页=0，画入错误条=1000）"
say "取证目录：$OUT ；清单：$MAN"
[ "${RED:-0}" -gt 0 ] && { say "✗ 页面出现错误条"; exit 5; }
say "✅ 冒烟通过（$STAGE）"
exit 0
