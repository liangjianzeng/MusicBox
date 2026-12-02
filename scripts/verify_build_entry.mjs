// 装包入口机检 —— 契约「装包入口必须真装」与「V4 的判据钉在要装的那颗包上」的**会咬人**的那一半
//
// 为什么单独一个脚本（2026-12-02）：今天两个最疼的 bug 都是**"没干活却回绿"**这一类 ——
//   ① `--install <目标>` 在全新构建那条路上**根本不装**，只打印一份处置指南就 rc=0；看日志的人以为装上了，
//      设备上躺着的还是 15 分钟前那颗脏包（`--help` 第 64 行白纸黑字承诺了"构建后装到该设备"）。
//   ② V4 把"脏的是脚本"当成"脏的是包体"，把一颗与 HEAD 逐字相同的干净包拦在机外；人为了装机去用
//      MB_ALLOW_DIRTY=1，日志里就多出一条**说谎的【申报】**（屏幕上不带 -dirty，日志却说装的是脏包）。
// 这两条都不是"跑一遍 flutter test 能发现"的：测试跑的是 Dart，坏的是**装包这条路**。所以这里用
// **stub adb 把真入口跑一遍**（一个字节都不往设备上写），再对着**变异过的入口副本**证明这些判据会咬。
//
// 规矩：本脚本只读设备侧（stub 出来的假 adb，压根不碰真机），不构建、不装真包、不动台账/quarantine。
// 变异体只存在于 mktemp 目录里的一份**副本**上，生产入口一个字都不改。
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';

const ROOT = path.resolve(import.meta.dirname, '..');
const ENTRY = path.join(ROOT, 'scripts', 'agent_build.sh');
const IDENTITY_SH = path.join(ROOT, 'scripts', 'mb_apk_identity.sh');
const APK = path.join(ROOT, 'src', 'app', 'build', 'app', 'outputs', 'flutter-apk', 'agent', 'app-debug.apk');
const PKG = 'com.musicbox.musicbox.agent';
const SELFTEST = process.argv.includes('--self-test');

const ok = [], warn = [], fail = [];
const pass = (m) => ok.push(m);
const note = (m) => warn.push(m);
const red = (m) => fail.push(m);

function sh(file, args, opts = {}) {
  const r = spawnSync(file, args, { cwd: ROOT, encoding: 'utf8', input: opts.input ?? '', timeout: 300000, ...opts });
  if (r.error) throw r.error;
  if (r.signal) return { rc: 124, out: `${r.stdout || ''}\n[超时被杀：${r.signal}]` };
  return { rc: r.status ?? 1, out: `${r.stdout || ''}${r.stderr || ''}` };
}

// ── 判据 A（静态·结构）：三条装包路径都必须走到"装完回读"那一份函数 ─────────────────────────
// 口径写死在这里，就是因为今天坏在"三条路里只有一条会装"：
//   复用腿（输入未变 ⇒ 复用权威产物）/ verify 腿（只校验+装）/ build 腿（真构建完再装）。
// 只数 `verify_install` 出现次数会被"定义处 + 注释"糊过去，所以按**分支块**查：
//   每个 `if [ -n "$INSTALL_TARGET" ]` 的 then 分支里必须有 verify_install（并且 build 腿要有临装前复验 run_check），
//   而 reinstall_guide 只许待在"没给 --install"的 else 分支里 —— **指南是兜底，不是交差**。
function blockEnd(lines, i, indent) {
  for (let j = i + 1; j < lines.length; j++) {
    const l = lines[j];
    if (l.startsWith(indent) && /^\s*(else|elif|fi)\b/.test(l.slice(indent.length))) return j;
  }
  return lines.length;
}
function structuralVerdicts(text) {
  const lines = text.split('\n');
  const v = [];
  const isDef = (l) => /^\s*[A-Za-z_][A-Za-z0-9_]*\s*\(\)\s*\{/.test(l);
  const callLines = lines.filter((l) => /\bverify_install\b/.test(l) && !isDef(l) && !/^\s*#/.test(l));
  // A1：三条路径各一处（复用 / verify / build），少一处就是有条路只打指南不装包
  if (callLines.length < 3) v.push(`调用 verify_install 的地方只有 ${callLines.length} 处 —— 复用 / verify / build 三条路各需一处，少一条就是有条路给了 --install 却不装`);
  // A3：三条路的**段内**都必须各自出现一次（按段查，防止"三处全挤在一条路上"糊过 A1）
  const codeOnly = lines.map((l) => (/^\s*#/.test(l) ? '' : l));   // 注释/help 里出现的"复用 / verify / build"字样不算锚点
  // 三条路径各有一个**锚点**；每个 verify_install 调用点归给"它上面最近的那个锚点"，三条都得有人认领。
  // 为什么按锚点归而不是数次数：今天坏的是"三条路里只有一条会装"——数次数会被"三处全挤在一条路上"糊过去。
  const ANCHORS = [
    ['复用腿（输入未变 ⇒ 复用权威产物）', /无需重编/],
    ['verify 腿（只校验后装）', /^\s*if \[ "\$MODE" = verify \]; then/],
    ['build 腿（真构建完再装）', /· 构建：MB_APP_ID_SUFFIX/],
  ];
  const covered = new Set();
  const callIdxs = lines.map((l, i) => (/\bverify_install\b/.test(l) && !isDef(l) && !/^\s*#/.test(l) ? i : -1)).filter((i) => i >= 0);
  for (const ci of callIdxs) {
    let best = -1, bestLeg = null;
    for (const [label, re] of ANCHORS) {
      for (let i = 0; i < ci; i++) if (re.test(codeOnly[i]) && i > best) { best = i; bestLeg = label; }
    }
    if (bestLeg) covered.add(bestLeg);
  }
  for (const [label] of ANCHORS) {
    if (!covered.has(label)) {
      v.push(`${label}没有认领任何 verify_install 调用点 —— 这条路径给了 --install 却不装（今天那个 bug 的形状：--help 承诺了装、日志打指南、rc=0、设备上是 15 分钟前的旧包）`);
    }
  }
  // A2：每个 INSTALL_TARGET 闸门 —— 装包分支必须含 verify_install；V4 前置闸由 C 判据管，跳过
  for (let i = 0; i < lines.length; i++) {
    if (!/if\s+\[\s+-n\s+"\$INSTALL_TARGET"\s*\]\s*;\s*then/.test(lines[i])) continue;
    const indent = (lines[i].match(/^[ \t]*/) || [''])[0];
    const body = lines.slice(i + 1, blockEnd(lines, i, indent)).join('\n');
    const isV4Gate = /mb_assert_install_allowed|v4_artifact_is_clean/.test(body);
    const isInstallGate = /install\s+-r|·\s*安装|verify_install|verify_install\b/.test(body);
    if (isV4Gate && !isInstallGate) continue;
    if (!/\bverify_install\b/.test(body)) {
      v.push(`第 ${i + 1} 行的「if [ -n "$INSTALL_TARGET" ]; then」是要装包的分支，里面却**没有 verify_install** —— 这一条路只打处置指南就 rc=0 = 违约`);
    }
    if (!/\brun_check\b/.test(body) && /flutter build|重新编译|开始构建/.test(text.slice(0, text.indexOf(lines[i])))) {
      note(`第 ${i + 1} 行的装包分支没有 run_check（临装前复验）—— 构建腿建议补上，防"校验通过→两次拷贝之间被重编"`);
    }
  }
  // A4：指南是兜底不是交差 —— 不许在 --install 的 then 分支里"只打指南"
  for (let i = 0; i < lines.length; i++) {
    if (!/\breinstall_guide\b/.test(lines[i]) || isDef(lines[i])) continue;
    const back = lines.slice(Math.max(0, i - 20), i).join('\n');
    if (/if\s+\[\s+-n\s+"\$INSTALL_TARGET"\s*\]\s*;\s*then/.test(back)
        && !/\bverify_install\b/.test(back) && !/^\s*else\b/m.test(back)) {
      v.push(`第 ${i + 1} 行在 --install 的 then 分支里直接打 reinstall_guide 且前面没有 verify_install —— 拿指南当交差`);
    }
  }
  return v;
}

// ── 假设备：adb 这一层由 scripts/mb_stub_adb.sh 顶掉（一个字节都不往真机写）───────────
// 目标名故意用 `STUB-NOT-A-REAL-DEVICE`：就算 stub 哪一条没接住，真 adb 也只会报 device not found，不会误装。
const STUB_ADB = path.join(ROOT, 'scripts', 'mb_stub_adb.sh');
function makeStub(dir) {
  const state = path.join(dir, 'state');
  const log = path.join(dir, 'calls.log');
  fs.writeFileSync(state, 'VN=0000000·agent\nVC=1\nLUT=2026-11-01 00:00:00\n');
  fs.writeFileSync(log, '');
  if (!fs.existsSync(STUB_ADB)) red(`假 adb 不在：${STUB_ADB} —— 装包入口的行为判据跑不了`);
  return { stub: STUB_ADB, state, log };
}

function runEntry(dir, { stub, mode = 'verify', extraEnv = {}, wantTarget = 'STUB-NOT-A-REAL-DEVICE', entry = ENTRY } = {}) {
  const evRoot = path.join(dir, 'evidence');
  const env = {
    ...process.env,
    MB_ADB: stub,
    MB_DEVICE_TAG: 'stubgate',
    MB_EVIDENCE_ROOT: evRoot,
    STUB_LOG: path.join(dir, 'calls.log'),
    STUB_STATE: path.join(dir, 'state'),
    STUB_APK: APK,
    STUB_PKG: PKG,
    PATH: `/usr/bin:/bin:${process.env.PATH || ''}`,
  };
  delete env.MB_ALLOW_DIRTY;
  Object.assign(env, extraEnv);
  const r = sh('bash', [entry, `--${mode}`, '--install', wantTarget], { env });
  return r;
}

function artifactIdentity() {
  const r = sh('bash', ['-c', `source '${IDENTITY_SH}' >/dev/null 2>&1; mb_sidecar_get "$(mb_sidecar_path '${APK}')" versionName`]);
  return (r.out || '').trim();
}

function main() {
  if (!fs.existsSync(APK)) { red(`权威产物不在（${APK}）—— 装包入口的行为判据没法跑（先跑一次 bash scripts/agent_build.sh --check）`); return finish(); }
  const entryText = fs.readFileSync(ENTRY, 'utf8');
  const vn = artifactIdentity();
  if (!vn) { red('读不出权威产物的身份（sidecar 不在）—— 装包入口判据全免谈'); return finish(); }

  // ── A：静态结构 ────────────────────────────────────────────────────────────
  const v = structuralVerdicts(entryText);
  if (v.length === 0) pass(`三条装包路径都走到"装完回读"（verify_install 调用点 ${entryText.split('\n').filter((l) => /\bverify_install\b/.test(l) && !/^verify_install\s*\(\)/.test(l.trim())).length} 处，两个 INSTALL_TARGET 闸门都在 then 里装）`);
  else v.forEach(red);

  const vcOf = () => {
    const r = sh('bash', ['-c', `source '${IDENTITY_SH}' >/dev/null 2>&1; mb_sidecar_get "$(mb_sidecar_path '${APK}')" versionCode`]);
    return ((r.out || '').trim() || '1');
  };
  const vc = vcOf();
  // 当前 HEAD 该有的那颗干净身份（问唯一真源要 gitShort，不在这里自己 git rev-parse）
  const gs = sh('bash', ['-c', `source '${IDENTITY_SH}' >/dev/null 2>&1; mb_git_short '${ROOT}' 2>/dev/null || echo unknown`]);
  const headVn = `${((gs.out || '').trim() || 'unknown')}·agent`;
  const cleanMatch = vn === headVn;

  // ── B：行为·正向 —— 给了 --install 就必须**真的**调 install，并且回读全绿 ──────────
  const dirB = fs.mkdtempSync(path.join(os.tmpdir(), 'mb-entry-ok-'));
  const stB = makeStub(dirB);
  const envB = { STUB_VN: vn, STUB_VC: vc, STUB_LUT: '2026-12-02 23:59:59' };
  // 权威那颗 == 当前 HEAD 该有的那颗 ⇒ 豁免该生效 ⇒ **不许**带 MB_ALLOW_DIRTY（带了就是自己把要验的路绕开）；
  // 不等（HEAD 已经走在前面）⇒ 豁免按设计作废，此时正向跑只能显式 MB_ALLOW_DIRTY=1 才能走到装包那段。
  const envBfinal = cleanMatch ? envB : { ...envB, MB_ALLOW_DIRTY: '1' };
  if (!cleanMatch) note(`权威那颗是「${vn}」，当前 HEAD 该有的干净身份是「${headVn}」⇒ 豁免按设计作废（HEAD 一动即作废）。正向跑只能带 MB_ALLOW_DIRTY=1 走到装包段；「申报不许说谎」那一档本轮只由变异体证明能被看见。`);
  const rb = runEntry(dirB, { stub: stB.stub, extraEnv: envBfinal });
  const calls = fs.existsSync(stB.log) ? fs.readFileSync(stB.log, 'utf8') : '';
  if (rb.rc !== 0) red(`正向装包（verify 腿）返回 ${rb.rc}：\n${rb.out.split('\n').slice(-12).join('\n')}`);
  else pass('verify 腿带 --install 跑通（rc=0）');
  if (!/\binstall -r\b/.test(calls)) red('stub adb **没收到过 install** —— 入口又"只打指南不装包"了（今天那个 bug 的形状）');
  else pass('stub adb 收到了 `install -r`（真调了装包这条命令）');
  if (!/装成功（合取式全绿）/.test(rb.out)) red('没打出「装成功（合取式全绿）」—— 五件套回读没走完');
  else pass('打出了「装成功（合取式全绿）」= 五件套回读确实跑了');

  // ── B2：行为·反例 —— adb 回 Success 但设备上还是旧身份 ⇒ 必须红 ─────────────────
  const dirS = fs.mkdtempSync(path.join(os.tmpdir(), 'mb-entry-stale-'));
  const stS = makeStub(dirS);
  // 反例必须与正向跑**同一套前置**（同一份 MB_ALLOW_DIRTY 分流），否则它会先被 V4 拦下、
  // 红的是 V4 而不是五件套 —— 那样这条反例就成了摆设（今天写的时候就踩过这一下）。
  const rs = runEntry(dirS, { stub: stS.stub, extraEnv: { ...envBfinal, STUB_STALE: '1' } });
  if (rs.rc === 0) red('反例没咬：adb 回了 Success、设备侧回读仍是旧身份，入口却返回 0 —— "Success 不算数"那条判据是摆设');
  else pass(`反例咬住了：adb 回 Success 但设备侧身份没变 ⇒ 入口判红（rc=${rs.rc}）`);
  if (!/设备上不是这颗包|装后 version(Name|Code)|adb 的输出（上面那几行）不算数/.test(rs.out)) {
    red('反例虽然返回了非零，但红字里既没有"设备上不是这颗包"也没有"装后 versionName/versionCode"、也没有"adb 的输出不算数" —— 判红的不是五件套，得查是谁让它非零的');
  } else {
    pass('反例的红字落在五件套上（adb 的 Success 不算数，以设备侧回读为准）');
  }

  // ── C：V4【申报】不许说谎 ──────────────────────────────────────────────────
  // 屏上身份不带 -dirty（sidecar 说了算）⇒ 日志里**不许**出现脏包申报。
  const dirty = vn.includes('-dirty');
  if (!dirty && cleanMatch) {
    if (/【申报】|装的是脏包/.test(rb.out)) red(`屏上身份「${vn}」不带 -dirty，日志里却打出脏包申报 —— 【申报】在说谎（契约禁止）`);
    else pass(`屏上身份「${vn}」不带 -dirty，日志里没有脏包申报（工作区脏但没进包 ⇒ 走的是"钉在包体上"的豁免）`);
    if (!/V4 说明|没有一个进这颗包/.test(rb.out) && /未提交改动|工作区/.test(rb.out)) note('工作区脏但没打出 V4 说明 —— 豁免路径的说明文字换了？（不影响判据，登记一下）');
  } else if (!dirty) {
    note(`「申报不许说谎」的正向档本轮不适用（HEAD=${headVn} 与权威那颗 ${vn} 不同）；变异体那一档仍在验它能不能被看见`);
  } else {
    note(`权威产物身份「${vn}」带 -dirty（脏树构建），【申报】这一档本轮不适用`);
  }

  // ── D：装包前的**只读连通性探测**（2026-12-02 老板在验收机上看到红横幅，我们在开发机上 curl 到 200 就当没事）──
  //   三条判据：① 探测必须站在**设备上**发（stub 日志里要看得见 curl；实现里出现本机 curl ⇒ 红）；
  //   ② 服务端故意不通 ⇒ 红字必须逐字给三样（基址 / 设备侧失败原文 / "这不是装包失败，是这台连不上服务端"），
  //      而**装包照做**（rc 仍 0）—— 装包与连通是两件事，混成一个就是把两个病当一个治；
  //   ③ 设备侧没有 http 工具 ⇒ 必须写「未测」并给原因，**不许拿本机 curl 顶这一格**。
  // （本文件没有 head()：判据段落名只在注释里，输出统一走 pass/red/note 的小结）
  {
    const idText = fs.readFileSync(IDENTITY_SH, 'utf8');
    const bad = [];
    idText.split('\n').forEach((ln, i) => {
      if (/^\s*#/.test(ln)) return;                       // 注释里提 curl 不算
      if (!/\bcurl\s+-[A-Za-z]/.test(ln)) return;             // 只盯**真调用**（curl 带 flag）；`grep -q 'curl'`、提示语里提一句 curl 都不算
      if (!/\$adb_bin|\$ADB_BIN/.test(ln) || !/\bshell\b/.test(ln)) bad.push(`      ${i + 1}: ${ln.trim().slice(0, 88)}`);
    });
    if (bad.length) red(`探测实现里有**不挂在 adb shell 上**的 curl（拿本机 curl 冒充设备侧 = 今天犯过的错）：\n${bad.join('\n')}`);
    else pass('探测全程挂在 `adb -s <目标> shell` 上，实现里没有一条本机 curl');

    const dD = fs.mkdtempSync(path.join(os.tmpdir(), 'mb-entry-probe-'));
    const sD1 = makeStub(dD);
    const rD1 = runEntry(dD, { stub: sD1.stub, extraEnv: envBfinal });
    const callsD1 = fs.existsSync(sD1.log) ? fs.readFileSync(sD1.log, 'utf8') : '';
    if (!/curl -sS/.test(callsD1)) red('stub adb **没收到过设备侧 curl** —— 探测又回到本机打了（本机通不代表设备通）');
    else pass('探测确实从设备侧发（stub 日志里看得见 `curl -sS …`）');
    if (!/设备侧实测 http_code=2/.test(rD1.out)) red('服务端明明通（stub 回 200），入口却没打出设备侧的 http_code=2xx —— 探测这一格白跑（现场看不见判据走了哪条）');
    else pass('通的时候如实打「设备侧实测 http_code=2xx」（不制造假红）');

    const sD2 = makeStub(dD);
    const rD2 = runEntry(dD, { stub: sD2.stub, extraEnv: { ...envBfinal, STUB_PROBE: 'fail' } });
    if (rD2.rc !== 0) red(`服务端故意不通，入口却 rc=${rD2.rc} —— 连通性把装包绑死了（契约：不可达只打红字，**不阻断装包**）`);
    else pass('服务端不通时装包照做（rc=0）—— 装包与连通没有混成一件事');
    const needD = [['探测到的基址', /探测到的基址/], ['设备侧的失败原文', /设备侧的失败原文/], ['"这不是装包失败，是这台连不上服务端"', /这不是装包失败，是这台连不上服务端/]];
    const missD = needD.filter(([, re]) => !re.test(rD2.out)).map(([n]) => n);
    if (missD.length) red(`不通时的红字缺件（老板要的三样，缺：${missD.join('、')}）—— 让人装完包才发现连不通，正是要治的病：\n${rD2.out.split('\n').slice(-14).join('\n')}`);
    else pass('不通时红字三样齐：基址 + 设备侧失败原文 + 「这不是装包失败，是这台连不上服务端」');
    if (!/装成功（合取式全绿）/.test(rD2.out)) red('不通那一跑里五件套回读没走完（红字不该顺带把装包判据跳掉）');
    else pass('连通性不通的那一轮，五件套回读仍然走完（两件判据互不遮蔽）');

    const sD3 = makeStub(dD);
    const rD3 = runEntry(dD, { stub: sD3.stub, extraEnv: { ...envBfinal, STUB_NOTOOLS: '1' } });
    if (!/没测|未测/.test(rD3.out) || /设备侧实测 http_code=2/.test(rD3.out)) red('设备侧没有 http 工具，入口却没写「没测/未测」（甚至拿 200 冒充测过了）—— 本机 curl 顶格就是这种形状');
    else pass('设备侧没有 curl/nc ⇒ 明写「没测」并给原因，没有冒充成"通"');

    const sD4 = makeStub(dD);
    const rD4 = runEntry(dD, { stub: sD4.stub, extraEnv: { ...envBfinal, STUB_PREFS: 'http://100.81.83.59:7910' } });
    if (!/7910/.test(rD4.out) || !/服务器设置|shared_prefs/.test(rD4.out)) red('设备上「服务器设置」存过基址（7910），探测却仍打打包默认 —— 探测没跟着设备真正要连的那个走，等于没测');
    else pass('探测跟着设备上真正要连的基址走（shared_prefs 里存过就打那颗，不拿打包默认糊）');
  }

  if (SELFTEST) {
    // ── 变异自证：判据必须"装反时红" ────────────────────────────────────────
    const dirM = fs.mkdtempSync(path.join(os.tmpdir(), 'mb-entry-mut-'));
    // 变异 1：把构建腿的 verify_install 摘掉（今天那个 bug 的形状）⇒ 静态判据必须红
    const mutNoInstall = entryText.replace(/^(\s*)verify_install "\$INSTALL_TARGET" "\$MB_VERSION_NAME" "\$MB_VERSION_CODE"(\s*\|\|\s*exit 1)?/m, '$1:# 变异：装包被摘掉');
    if (mutNoInstall === entryText) red('变异 1 没生效（构建腿的 verify_install 调用点形状变了？判据 A 可能已经抓不到它）');
    else {
      const mv = structuralVerdicts(mutNoInstall);
      if (mv.length === 0) red('变异 1 没咬：把装包摘掉之后静态判据还是绿的 ⇒ 这一条是装饰');
      else pass(`变异 1 咬住了：摘掉构建腿的 verify_install ⇒ 静态判据报 ${mv.length} 条红（「给了 --install 却不装」）`);
    }
    // 变异 3：把入口里"装包前只读探测"整段摘掉（今天的病：装完包才发现那台连不上服务端）
    // ⇒ 判据 D 的"不通时红字三样"必须跟着消失。消失不了 = 那三样是别处顺手打的，D 抓不到"探测没做"。
    const mutNoProbe = entryText.replace(/# ── 装包前只读探测[\s\S]*?\n  fi\n\n/, '  # （变异：装包前探测被整段摘掉）\n');
    if (mutNoProbe === entryText) red('变异 3 没生效（入口里那段探测的形状变了，正则抓不住 ⇒ D 的覆盖面要跟着改）');
    else {
      const mp3 = path.join(ROOT, 'scripts', '.mb-mutation-agent_build-probe.sh');
      fs.writeFileSync(mp3, '#!/usr/bin/env bash\n# ⚠ scripts/verify_build_entry.mjs 生成的**变异副本**（摘掉装包前探测用来自证判据会咬），不是入口，别执行它。\n' + mutNoProbe.replace(/^#!\/usr\/bin\/ env bash\n/, ''), { mode: 0o755 });
      const rm3 = runEntry(dirM, { stub: makeStub(dirM).stub, extraEnv: { ...envBfinal, STUB_PROBE: 'fail' }, entry: mp3 });
      const gone = [/探测到的基址/, /设备侧的失败原文/, /这不是装包失败，是这台连不上服务端/].filter((re) => !re.test(rm3.out)).length;
      if (rm3.rc === 0 && gone === 3) pass('变异 3 咬住了：探测整段摘掉 ⇒ 红字三样全消失（D 真能抓到"装包前没探测"，不是装饰）');
      else if (rm3.rc !== 0 && gone < 3) note(`变异 3 部分生效：rc=${rm3.rc} 且三样还剩 ${3 - gone} 样 —— 有一样是别处打的，登记（不判红，但覆盖面比预期弱）`);
      else red(`变异 3 没咬：探测整段被摘掉，红字三样却还剩 ${3 - gone} 样（rc=${rm3.rc}）—— D 的那三条断言抓不住"探测没做"`);
      try { fs.rmSync(mp3, { force: true }); } catch { note('变异 3 的副本没收回（不影响判据，下次跑会覆盖）'); }
    }

    // 变异 2：把 V4 豁免钉死（回到"脏的是脚本也拦包体"）⇒ 干净包被拒 + 强过就得到说谎的申报
    const mutNoExempt = entryText.replace(/\bmb_v4_artifact_is_clean\b/g, 'mb_v4_artifact_is_clean_MUTATED_UNLIKELY');
    if (mutNoExempt === entryText) red('变异 2 没生效（入口里不再调 mb_v4_artifact_is_clean？那"钉在包体上"这条就没接上）');
    else {
      // 变异副本**只能落在 scripts/ 里**：入口用 BASH_SOURCE 推仓库根，挪到 tmp 就找不到 src/app 了。
      const mp = path.join(ROOT, 'scripts', '.mb-mutation-agent_build.sh');
      fs.writeFileSync(mp, mutNoExempt.replace(/^#!\/usr\/bin\/ env bash\n/, '#!/usr/bin/env bash\n# ⚠ 这是 scripts/verify_build_entry.mjs 生成的**变异副本**（把 V4 豁免钉死用来自证判据会咬），不是入口，别执行它。\n'), { mode: 0o755 });
      const r2 = runEntry(dirM, { stub: makeStub(dirM).stub, extraEnv: envB, entry: mp });
      if (r2.rc === 0) note('变异 2：豁免被钉死后仍然放行 —— 说明工作区此刻并不脏，这一档要在脏树时才咬（登记，不算红）');
      else if (/V4 拒装/.test(r2.out)) pass(`变异 2 咬住了：豁免被钉死 ⇒ 与 HEAD 逐字相同的干净包被 V4 拒装（rc=${r2.rc}）`);
      else red(`变异 2 之后既没放行也没打出「V4 拒装」（rc=${r2.rc}）—— 拒装路径的形状变了，判据要跟着改`);
      // 同一条变异体 + MB_ALLOW_DIRTY=1 ⇒ 必须冒出【申报】，而屏上身份不带 -dirty ⇒ 这就是"说谎的申报"
      const r3 = runEntry(dirM, { stub: makeStub(dirM).stub, extraEnv: { ...envB, MB_ALLOW_DIRTY: '1' }, entry: mp });
      if (!dirty && /【申报】|装的是脏包/.test(r3.out)) pass('说谎的申报**能被看见**：豁免被钉死 + MB_ALLOW_DIRTY=1 ⇒ 日志冒出【申报】而屏上身份不带 -dirty（正向判据能抓到它）');
      else if (!dirty) red('说谎申报的可见性没验成：变异体 + MB_ALLOW_DIRTY=1 却没打出【申报】—— 正向那条"不许说谎"是 vacuous');
      // 自证完把**自己刚生成的**那份变异副本收回（固定字面量路径，只此一个文件；
      // 构建产物一律走 quarantine 的 mv，那边零 rm —— 这条不属于那一类）。
      try { fs.rmSync(mp, { force: true }); } catch { note('变异副本没收回（不影响判据，下次跑会覆盖）'); }
    }
  }

  finish();
}

function finish() {
  console.log('\n── 装包入口机检（契约：装包入口必须真装 / V4 判据钉在包体上）' + (SELFTEST ? ' [含变异自证]' : '') + ' ──');
  ok.forEach((m) => console.log('  ✓ ' + m));
  warn.forEach((m) => console.log('  ! ' + m));
  fail.forEach((m) => console.log('  ✗ ' + m));
  console.log(`\n  小结：绿 ${ok.length}｜提醒 ${warn.length}｜红 ${fail.length}`);
  if (fail.length) { console.log('  ⇒ 装包入口不许入仓（红项在上面原文）'); process.exit(1); }
  console.log('  ⇒ 装包入口通过');
  process.exit(0);
}

main();
