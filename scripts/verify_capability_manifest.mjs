#!/usr/bin/env node
// ─────────────────────────────────────────────────────────────────────────────
// scripts/verify_capability_manifest.mjs —— 「这颗包到底带没带这些能力」的机检（2026-12-01）
//
// 老板原话：「打包的版本太乱了，智能体、复刻的能力为什么经常打包还会经常丢」。
// 今天量到的三条根因，本脚本各对一条：
//  ① 装错 / 装旧（共用产物路径 + versionCode 恒 1 ⇒ adb 回 Success 而设备上还是旧码）
//     ⇒ 产物 sidecar 现在必须带 `capability` 块，且与本脚本**当下**从构建输入算出的清单逐项相等；
//       versionName 必须合身份形状、versionCode 必须比 ledger 里上一轮大、sha256 必须与包体实测一致。
//  ② 真丢（`refreshSkills()` 全仓无调用方 ⇒ 模型永远只见 APK 内置那几条技能）
//     ⇒ `skills.serverMerge.wired` 为 false 直接判红（见 --help 的"机检项"表）。
//  ③ 假开关（屏幕上写着有、端上一个字节都没读）
//     ⇒ 清单一律从**构建输入**（Dart 源码里的注册表 / 常量 / 装配调用点）算，
//       绝不去读 UI 展示用的那份东西 —— UI 说"带"不算带，装配现场说带才算。
//
// 用法：
//   node scripts/verify_capability_manifest.mjs                      # 构建输入清单 vs 期望表（有产物就一并核产物）
//   node scripts/verify_capability_manifest.mjs --emit               # 只吐清单 JSON（agent_build.sh 写进 sidecar 用）
//   node scripts/verify_capability_manifest.mjs --apk <权威apk> [--sidecar <p>] [--ledger <p>] [--line <package>] [--line-id <id>]
//   node scripts/verify_capability_manifest.mjs --self-test          # 自检：喂一份残缺清单，必须报红（防机检自己变假绿）
//
// 缺省核验**本条线的权威产物** …/flutter-apk/${MB_LINE_ID:-agent}/app-debug.apk；
// 拿共用落地区（scratch）那颗来核 → 直接判红（两条线共用它，"抓错文件"就是今天装错包的形状）。
//
// 退出码：0=齐；1=有机检项红（缺档位 / 缺必需工具 / skills 注入为 0 / 身份不合规 / 产物与清单不符）；
//         2=用法错（缺期望表、缺源文件这类没法判的情况）。
//
// 纪律：本脚本**只读**，一个字节都不写盘（--emit 也只往 stdout 打）。
// ─────────────────────────────────────────────────────────────────────────────
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { execFileSync, spawnSync } from 'node:child_process';

const ROOT = path.resolve(import.meta.dirname, '..');
const APP = path.join(ROOT, 'src', 'app');
const LIB = path.join(APP, 'lib');
const TOOLS_DIR = path.join(LIB, 'features', 'agent', 'tools');
const SKILLS_DIR = path.join(LIB, 'features', 'agent', 'skills');
const EXPECTED_FILE = path.join(ROOT, 'scripts', 'capability_expected.json');
const APK_DIR = path.join(APP, 'build', 'app', 'outputs', 'flutter-apk');
// 一条线一个权威产物目录（2026-12-01，正文见 CONTRACTS.md「一条线一个工作区、一条线一颗权威产物」）：
//   · APK_DIR/app-debug.apk      = gradle 的**落地区（scratch）**，两条线共用 → **不是**校验/装包的候选，见到就判红；
//   · APK_DIR/<lineId>/…          = 权威产物 + sidecar + ledger，**只认这颗**。
// lineId 与 scripts/mb_apk_identity.sh 的 mb_line_* 同源：MB_LINE_ID（缺省 agent）/ --line-id。
const LINE_ID = process.env.MB_LINE_ID || 'agent';
if (!/^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$/.test(LINE_ID)) {
  console.error(`✗ 非法 MB_LINE_ID：'${LINE_ID}'（只许字母/数字开头 + 字母/数字/._- ，长 1–32）`);
  process.exit(2);
}
const SCRATCH_APK = path.join(APK_DIR, 'app-debug.apk');
const AUTH_DIR = path.join(APK_DIR, LINE_ID);
const DEFAULT_APK = path.join(AUTH_DIR, 'app-debug.apk');
const DEFAULT_LEDGER = path.join(AUTH_DIR, '.mb-identity.ledger');
const SHARED_LEDGER = path.join(APK_DIR, '.mb-identity.ledger');

// 身份形状：**唯一真源是 scripts/mb_apk_identity.sh 的 MB_ID_RE_CANON**，这里只是它的镜像（两处不同口径
// 就会出现"机检绿、构建侧红"那种自相矛盾，所以 ① 的形状判定与 ② 的 --self-test 都从这里读）。
//   · V1（2026-12-02 起，唯一入口只发这一种）：`<git7>[-dirty]·<lineId>`，例 `8098209·agent` —— **里面没有时钟**；
//   · legacy：`<git>-<12 位分钟戳>`，2026-12-02 之前那批（`8098209-202612021639`），**只用于认旧物**，
//     拿它 mint 新号就是违约（V1：身份里不许出现时间戳）—— 所以这里还有一条"新产物不许是 legacy 形状"的判定。
// V1 补（2026-12-02 二稿，lead 拍板「取更硬的那一种」）：脏构建的身份并上构建输入指纹前 6 位，
// 形如 `8098209-dirty+444903·agent`。`+<6 hex>` 只许跟在 -dirty 之后（干净构建不许带）。
// 为什么：(commit, dirty, lineId) 在脏树下对"内容变了"不敏感 —— 实测过同一身份 / 同一个号底下躺两份字节，
// 「我的」那一格两版完全同名 ⇒ 人工验收机拿到哪一颗没人知道。口径唯一在 scripts/mb_apk_identity.sh，这里只是认账。
const ID_RE_CANON = /^([0-9a-fA-F]{7,40}|unknown)(-dirty(\+[0-9a-f]{6})?)?·[A-Za-z0-9][A-Za-z0-9._-]{0,31}$/;
const ID_RE_LEGACY = /^([0-9a-fA-F]{7,40}|unknown)-\d{12}$/;
// ID_RE = "两种形状之一"。**由上面两条拼出来，不再手写第三份** —— 2026-12-02 实测：这里原本是手抄的第三份正则，
// V1 补给身份加了 `+fp6`，我只改了 ID_RE_CANON 就漏了它，结果 `3c47133-dirty+57831f·agent` 被自己的机检判成
// "不是本入口编的"（产物被 mv 进 quarantine）。一个形状三份抄本 = 必有一份漂移，从此按构造取。
const ID_RE = new RegExp(
  `^(?:${ID_RE_CANON.source.replace(/^\^|\$$/g, '')}|${ID_RE_LEGACY.source.replace(/^\^|\$$/g, '')})$`
);
// 与 mb_apk_identity.sh 的"≥8 位连续数字就是时间戳混进身份"同一条判据
const TS_IN_ID = /[0-9]{8,}/;

const IDENTITY_SH = path.join(ROOT, 'scripts', 'mb_apk_identity.sh');
const EVIDENCE_ROOT = process.env.MB_EVIDENCE_ROOT || path.join(ROOT, 'tmp', 'evidence');
/** 找那份"实物"：tmp/evidence/<机>-<身份>/dumpsys-peruser*.txt 里最新、且真带 User 块的那一份。
 *  找不到就返回 null —— 调用方必须把"未做"明打明写出来（实物禁令：没有实物就不许有那条判词）。 */
function pickPeruserEvidence() {
  if (process.env.MB_PERUSER_EVIDENCE) {
    return fs.existsSync(process.env.MB_PERUSER_EVIDENCE) ? process.env.MB_PERUSER_EVIDENCE : null;
  }
  if (!fs.existsSync(EVIDENCE_ROOT)) return null;
  const cands = [];
  for (const d of fs.readdirSync(EVIDENCE_ROOT, { withFileTypes: true })) {
    if (!d.isDirectory()) continue;
    const dir = path.join(EVIDENCE_ROOT, d.name);
    for (const f of fs.readdirSync(dir)) {
      if (!/^dumpsys-peruser.*\.txt$/.test(f)) continue;
      const p = path.join(dir, f);
      let st; try { st = fs.statSync(p); } catch { continue; }
      if (!st.size) continue;
      const t = fs.readFileSync(p, 'utf8');
      if (!/^[ \t]*User [0-9]+:/m.test(t)) continue;          // 连 User 块都没有的"实物"不算实物
      if (!/installed=/.test(t)) continue;
      cands.push({ p, mtime: st.mtimeMs });
    }
  }
  cands.sort((a, b) => b.mtime - a.mtime);
  return cands.length ? cands[0].p : null;
}

const SIDECAR_REQUIRED_FIELDS = ['sha256', 'versionName', 'versionCode', 'package', 'mtime', 'gitHead'];

// —————————————————————————— 小工具 ——————————————————————————
const C = process.stdout.isTTY ? { r: '\x1b[31m', g: '\x1b[32m', y: '\x1b[33m', b: '\x1b[1m', z: '\x1b[0m' }
  : { r: '', g: '', y: '', b: '', z: '' };
const red = (s) => `${C.r}✗ ${s}${C.z}`;
const green = (s) => `${C.g}✓ ${s}${C.z}`;
const amber = (s) => `${C.y}! ${s}${C.z}`;
const head = (s) => `\n${C.b}${s}${C.z}`;

function rel(p) { return path.relative(ROOT, p); }
function readSrc(p) {
  if (!fs.existsSync(p)) fail(`读不到构建输入：${rel(p)}（清单必须从构建输入算，缺文件不许当"没有这项能力"糊过去）`, 2);
  return fs.readFileSync(p, 'utf8');
}
function exists(p) { return fs.existsSync(p); }

/**
 * 去掉注释，**只留代码**。
 *
 * 为什么这一步是机检的命根子：`refreshSkills()` 那条"有没有人调用"的判定，如果连注释里的
 * `refreshSkills()` 也算一次，那么我今天在三个文件里补的那些解释性注释就会把检查点亮成绿 ——
 * 一条**没人调用**的能力被机检判成"有人调"，比没有机检更坏（它会让下一个人不再去查）。
 * 所以调用点扫描一律在去注释后的文本上做。
 *
 * 刻意用**行级启发式**而不是完整词法器：这里唯一的敌人是"注释里的名字被当成调用点"。
 *  ① `//` 只有在前一个字符不是 `:` 时才算注释（`http://` 这种串里的双斜杠不是注释）；
 *  ② `/*` 只在行首（允许缩进）才算块注释 —— 本仓 Dart 里跨行块注释都是文档注释那种写法。
 * 误判方向是安全的：真把代码当注释丢掉的后果是"少算一个调用点 ⇒ 报红"，
 * 而漏删注释的后果是"多算一个调用点 ⇒ 假绿" —— 我们宁可多红一次让人来看，不要假绿。
 */
function stripComments(src) {
  const out = [];
  let inBlock = false;
  for (const line of src.split('\n')) {
    const trimmed = line.replace(/^\s+/, '');
    if (inBlock) {
      const end = line.indexOf('*/');
      if (end < 0) { out.push(''); continue; }
      inBlock = false;
      out.push(line.slice(end + 2));
      continue;
    }
    if (/^\/\*/.test(trimmed)) {
      const end = line.indexOf('*/');
      if (end < 0) { inBlock = true; out.push(''); continue; }
      out.push(line.slice(end + 2));
      continue;
    }
    let cut = -1;
    for (let i = 0; i < line.length - 1; i++) {
      if (line[i] === '/' && line[i + 1] === '/' && line[i - 1] !== ':') { cut = i; break; }
    }
    out.push(cut < 0 ? line : line.slice(0, cut));
  }
  return out.join('\n');
}

/** 去注释后的源码缓存（同一文件会被多轮扫描用到）。 */
const codeCache = new Map();
function codeOf(file) {
  if (!codeCache.has(file)) codeCache.set(file, stripComments(readSrc(file)));
  return codeCache.get(file);
}

/** 从 `if (cond) {` 里取 cond（括号配平，别用非贪婪正则 —— 条件里有 `)` 就会截错）。 */
function gateAt(lines, i) {
  for (let k = i; k >= Math.max(0, i - 8); k--) {
    const line = lines[k];
    const at = line.indexOf('if (');
    if (at < 0) continue;
    let depth = 0;
    let out = '';
    for (let p = at + 3; p < line.length; p++) {
      const ch = line[p];
      if (ch === '(') { depth++; if (depth === 1) continue; }
      if (ch === ')') { depth--; if (depth === 0) return out.trim(); }
      out += ch;
    }
    return out.trim(); // 条件跨行：这一版只取本行内的那一段，宁可少要一个 gate 也不要拼错
  }
  return null;
}

/** 用法错/无法判定就到此为止（退出码可与"机检红"区分开，红是 1，没法判是 2）。 */
function fail(msg, code = 1) {
  console.log(red(msg));
  process.exit(code);
}

function walk(dir, out = []) {
  if (!fs.existsSync(dir)) return out;
  for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
    const p = path.join(dir, e.name);
    if (e.isDirectory()) walk(p, out);
    else if (e.name.endsWith('.dart')) out.push(p);
  }
  return out;
}

function gitHead() {
  try {
    return execFileSync('git', ['rev-parse', 'HEAD'], { cwd: ROOT, encoding: 'utf8', timeout: 10000 }).trim();
  } catch {
    return 'unknown';
  }
}

function sha256(file) {
  return crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex');
}

// —————————————————————————— 清单：从构建输入算 ——————————————————————————

/** `static const int tierEasy = 0;` / `static const String replicaFlag = 'replicaMode';` */
function parseTierRegistry() {
  const src = readSrc(path.join(LIB, 'features', 'creation', 'tier_config.dart'));
  const consts = {};
  for (const m of src.matchAll(/static const int\s+(tier\w+)\s*=\s*(\d+)\s*;/g)) consts[m[1]] = Number(m[2]);
  const flags = {};
  for (const m of src.matchAll(/static const String\s+(\w+Flag)\s*=\s*'([^']*)'\s*;/g)) flags[m[1]] = m[2];
  const allStart = src.indexOf('List<CreationTierSpec> all = [');
  if (allStart < 0) fail('tier_config.dart 里找不到 `List<CreationTierSpec> all = [`（屏幕上那条档位条的唯一数据源）', 2);
  const allBlock = src.slice(allStart, src.indexOf('];', allStart));
  const specs = [];
  for (const m of allBlock.matchAll(/CreationTierSpec\(\s*([\s\S]*?)\n\s*\),/g)) {
    const body = m[1];
    const tierRef = (body.match(/tier:\s*(tier\w+)/) || [])[1];
    const label = (body.match(/label:\s*'([^']*)'/) || [])[1];
    const flagKeyRef = (body.match(/flagKey:\s*(\w+Flag)\b/) || [])[1];
    if (!tierRef) continue;
    specs.push({
      id: tierRef,
      tier: consts[tierRef] ?? null,
      label: label ?? '',
      flagKey: flagKeyRef ? (flags[flagKeyRef] ?? null) : null,
      flagKeyRef: flagKeyRef ?? null,
    });
  }
  return { consts, flags, specs };
}

/** 工具：`const String kXxxToolName = 'a.b';` + `AgentTool buildXxxTool(` + 谁调了它。 */
function parseTools(libFiles, bootstrapFile) {
  const nameConsts = {}; // kXxxToolName -> 'a.b'
  const builders = {};   // buildXxx -> {file, toolConst}
  for (const f of walk(TOOLS_DIR)) {
    const src = readSrc(f); // 常量与 builder 名在注释里不会重复出现，这里用原文
    for (const m of src.matchAll(/const String\s+(k\w+ToolName)\s*=\s*'([^']*)'\s*;/g)) nameConsts[m[1]] = m[2];
    const lines = src.split('\n');
    let current = null;
    for (const line of lines) {
      const bm = line.match(/^\s*(?:AgentTool|Future<AgentTool>)\s+(build\w+Tool)\s*\(/);
      if (bm) { current = bm[1]; builders[current] = { file: f, toolConst: null, toolName: null }; continue; }
      if (current) {
        const nm = line.match(/name:\s*(k\w+ToolName)\s*,/);
        if (nm && !builders[current].toolConst) {
          builders[current].toolConst = nm[1];
          builders[current].toolName = nameConsts[nm[1]] ?? null;
        }
      }
    }
  }
  // 装配处显式传给了 buildAgentEngine 哪些参数（决定 `if (x != null)` 那道闸在伴创会话里到底成不成立）。
  const bootSrc = codeOf(bootstrapFile);
  const bootCall = bootSrc.slice(bootSrc.indexOf('buildAgentEngine('));
  const suppliedParams = new Set([...bootCall.matchAll(/^\s*([A-Za-z_]\w*)\s*:/gm)].map((m) => m[1]));
  // 调用点：装配侧（agent_config 的 buildAgentEngine / agent_bootstrap 的装配与挂载器）调了哪些 builder。
  const calls = {}; // builder -> [{file, gate, gateParam, supplied}]
  for (const f of libFiles) {
    const src = codeOf(f); // ← 去注释：注释里提一句 buildXxxTool( 不算调用点
    const lines = src.split('\n');
    lines.forEach((line, i) => {
      for (const name of Object.keys(builders)) {
        if (builders[name].file === f) continue; // 定义处不算调用
        if (!new RegExp(`\\b${name}\\(`).test(line)) continue;
        // 就近取一条 `if (...)` 当作挂载条件：`if (config.webSearchEnabled && webSearch != null)` 这种
        // "关着就在注册表里不存在"的写法，条件本身就是要机检的东西（它决定这条能力在不在这颗包里）。
        const gate = gateAt(lines, i);
        // 条件形如 `xxx != null` 时，这个 xxx 是 buildAgentEngine 的一个入参：
        // 伴创会话到底挂不挂得上，取决于装配处有没有把那个参数递进来（`catalog.lookup` 就没递）。
        const gp = gate ? (gate.match(/^([A-Za-z_]\w*)\s*!=\s*null$/) || [])[1] : null;
        (calls[name] ||= []).push({
          file: f,
          gate,
          gateParam: gp,
          supplied: gp ? suppliedParams.has(gp) : null,
        });
      }
    });
  }
  const tools = [];
  for (const [builder, meta] of Object.entries(builders)) {
    const cs = calls[builder] || [];
    const gate = cs.map((c) => c.gate).find(Boolean) ?? null;
    const gateParam = cs.map((c) => c.gateParam).find(Boolean) ?? null;
    const supplied = gateParam ? cs.some((c) => c.gateParam === gateParam && c.supplied) : null;
    tools.push({
      name: meta.toolName ?? null,
      nameConst: meta.toolConst ?? null,
      builder,
      definedIn: rel(meta.file),
      mounted: cs.length > 0,
      calledFrom: cs.map((c) => rel(c.file)),
      gate,
      // 伴创会话此刻是不是真挂得上：条件里的入参有没有被装配处递进来。
      mountedInCocreate: cs.length > 0 ? (gateParam ? supplied : true) : false,
    });
  }
  tools.sort((a, b) => String(a.name).localeCompare(String(b.name)));
  return { nameConsts, tools };
}

/** APK 内置技能（`kBuiltinSkills` 里那几条）+ 服务端下发那层到底有没有人拉。 */
function parseSkills(libFiles) {
  const src = readSrc(path.join(SKILLS_DIR, 'builtin_skills.dart'));
  const start = src.indexOf('kBuiltinSkills = [');
  if (start < 0) fail('builtin_skills.dart 里找不到 `kBuiltinSkills = [`（APK 内置的最小集，离线兜底的那几条）', 2);
  const block = src.slice(start, src.indexOf('\n];', start) > 0 ? src.indexOf('\n];', start) : src.length);
  const names = [];
  for (const m of block.matchAll(/AgentSkill\(\s*[\s\S]{0,200}?name:\s*'([^']*)'/g)) names.push(m[1]);

  // 服务端下发那一层（rank 150）到底有没有人拉：**只看去注释之后的调用点**。
  // 这是全脚本最容易"假绿"的一项 —— 定义旁边、文档里、测试里提一句 `refreshSkills()` 都不算有人调。
  const refreshCallers = [];
  const mergeCallers = [];
  for (const f of libFiles) {
    const lines = codeOf(f).split('\n');
    lines.forEach((line, i) => {
      if (/\brefreshSkills\s*\(/.test(line) && !/Future<bool>\s+refreshSkills\s*\(/.test(line)) {
        refreshCallers.push(`${rel(f)}:${i + 1}`);
      }
      if (/\.mergeRemote\s*\(/.test(line)) mergeCallers.push(`${rel(f)}:${i + 1}`);
    });
  }
  // 目录进 prompt 的那条路是**冻成字符串**还是**每步现取**：冻住的话拉回来也看不见（今天就是这样）。
  const runner = codeOf(path.join(LIB, 'features', 'agent', 'engine', 'agent_runner.dart'));
  const cfg = codeOf(path.join(LIB, 'features', 'agent', 'agent_config.dart'));
  const catalogLive = /skillsCatalogProvider\s*\?\.\s*call\(\)/.test(runner) && /skillsCatalogProvider\s*:/.test(cfg);
  const defaultSkillsEnabled = !/this\.skillsEnabled\s*=\s*false\s*,/.test(cfg);
  return {
    builtin: names,
    builtinCount: names.length,
    // 模型**保证**能看见的下限：内置集（服务端下发是增强，取不到就得退回这里）。
    injectedMin: defaultSkillsEnabled ? names.length : 0,
    defaultSkillsEnabled,
    catalogLive,
    serverMerge: {
      wired: refreshCallers.length > 0,
      refreshCallers,
      mergeCallers,
    },
  };
}

/** 装配现场：智能体档那条会话到底接没接线。 */
function parseAgentAssembly() {
  const boot = codeOf(path.join(LIB, 'features', 'agent', 'agent_bootstrap.dart'));
  const main = codeOf(path.join(LIB, 'main.dart'));
  const assembled = /AgentSession\s+buildCocreateSession\s*\(/.test(boot) && /buildAgentEngine\s*\(/.test(boot);
  const wiredIntoApp = /agentSessionProvider\.overrideWith\(/.test(main) && /buildCocreateSession\s*\(/.test(main);
  // 会话每回合开头有没有去对齐工具与技能（挂载器 + 拉取器）。这两个是"装配之外还会掉"的那一半。
  const webMountWired = /class\s+AgentWebSearchMount\b/.test(boot) && /webSearch\?\.sync\(/.test(boot);
  const skillsPullWired = /AgentSkillsRefresher\s*\(/.test(boot) && /_syncSkillsCatalog\s*\(\s*\)/.test(boot);
  return {
    assembled,
    wiredIntoApp,
    webMountWired,
    skillsPullWired,
    sessionClass: /class\s+AgentBridgeSession\b/.test(boot) ? 'AgentBridgeSession' : null,
  };
}

function computeManifest() {
  const libFiles = walk(LIB);
  const bootstrapFile = path.join(LIB, 'features', 'agent', 'agent_bootstrap.dart');
  const tiers = parseTierRegistry();
  const { tools } = parseTools(libFiles, bootstrapFile);
  const skills = parseSkills(libFiles);
  const agent = parseAgentAssembly();
  const replicaConst = tiers.consts.tierReplica;
  const replicaSpec = tiers.specs.find((s) => s.id === 'tierReplica');
  const replicaFlag = tiers.flags.replicaFlag ?? null;
  const shellFile = path.join(LIB, 'features', 'create', 'shell_replica.dart');
  const createPage = readSrc(path.join(LIB, 'features', 'create', 'create_page.dart'));
  const shellDeclared = exists(shellFile) && /class\s+ShellReplica\s+extends/.test(readSrc(shellFile));
  const shellRouted = /CreationTiers\.tierReplica\s*=>[\s\S]{0,120}?ShellReplica\s*\(/.test(createPage);
  return {
    schema: 'musicbox.capability.manifest/v1',
    generatedAt: new Date().toISOString(),
    gitHead: gitHead(),
    sources: {
      tierConfig: rel(path.join(LIB, 'features', 'creation', 'tier_config.dart')),
      bootstrap: rel(path.join(LIB, 'features', 'agent', 'agent_bootstrap.dart')),
      tools: rel(TOOLS_DIR),
      builtinSkills: rel(path.join(SKILLS_DIR, 'builtin_skills.dart')),
      shellReplica: rel(shellFile),
      createPage: rel(path.join(LIB, 'features', 'create', 'create_page.dart')),
    },
    tiers: {
      registry: tiers.specs,
      flags: tiers.flags,
      consts: tiers.consts,
    },
    agentTier: { ...agent, flagKey: tiers.flags.cocreateFlag ?? null },
    replicaTier: {
      registered: !!replicaSpec,
      tier: replicaConst ?? null,
      flagKey: replicaSpec?.flagKey ?? null,
      expectedFlagKey: replicaFlag,
      flagKeyOk: !!replicaSpec && replicaSpec.flagKey === replicaFlag,
      shellDeclared,
      shellRouted,
      present: !!replicaSpec && replicaSpec.flagKey === replicaFlag && shellDeclared && shellRouted,
    },
    tools,
    skills,
  };
}

// —————————————————————————— 期望表与判红 ——————————————————————————
/**
 * 为什么是"一张显式期望表"而不是"所有线都该带所有能力"：
 * 一条线本来就没有复刻档，和复刻档掉了，机检看到的**现象是同一个**（清单里没有它）。
 * 没有期望表，机检只能二选一：要么把前者也报成红（逼人绕开闸门），要么把后者也放过去（等于没检查）。
 * 所以每条线该带什么必须写死在 scripts/capability_expected.json 里，改动必须写注释说明为什么。
 */
function loadExpected() {
  if (!exists(EXPECTED_FILE)) fail(`缺期望表 ${rel(EXPECTED_FILE)} —— 没有它，机检分不出"本来就没有"和"掉了"`, 2);
  try {
    return JSON.parse(fs.readFileSync(EXPECTED_FILE, 'utf8'));
  } catch (e) {
    return fail(`期望表不是合法 JSON：${rel(EXPECTED_FILE)} —— ${e.message}`, 2);
  }
}

/** 期望表里一条线的合法项。写错名字（比如把 tiers.replicaTier 写成 replicaTier）会被静默忽略 ——
 *  而"静默忽略"在闸门里等于**少查一项还不说**，那是假绿的一种，必须红。 */
const EXPECTED_ENTRY_KEYS = new Set([
  'tiers', 'requiredTools', 'minSkillsInjected', 'requireServerSkillMerge', 'requireLiveSkillsCatalog',
]);
const TIER_KEYS = new Set(['agentTier', 'replicaTier']);
const TIER_VALUES = new Set(['required', 'optional', 'absent']);

/** `default` 是**地板**，不是备选：这条线没写的项一律由 default 补上（写了的才算覆盖）。
 *  以前是"命中 lines 就整条替换"，于是新登记一条线时少写一项 = 那一项从此不查，还不报 —— 假绿。 */
function mergeEntry(base, line) {
  if (!base) return line ?? null;
  if (!line) return base;
  const out = { ...base, ...line };
  out.tiers = { ...(base.tiers || {}), ...(line.tiers || {}) };
  if (Array.isArray(line.requiredTools)) out.requiredTools = line.requiredTools;
  return out;
}

/** 表本身的 lint：不认识的项 / 不认识的档位项 / 不认识的取值，一律红。 */
function lintEntry(key, raw, merged) {
  const reds = [];
  const entry = merged || raw;
  if (!raw) return reds;
  if (!merged) { // 没给合并结果时就按原样判形状（default 自己就是这种情况）
    return _lintKeys(key, raw).concat(_lintShape(key, raw));
  }
  // 项名对不对看**原始那一条**（写错位置的项不会出现在合并结果里，正是它该被逮住的地方）；
  // 形状对不对看**合并之后**那一份（default 是地板，线里没写不等于没有 —— 拿原始那份判形状会冤枉人）。
  return _lintKeys(key, raw).concat(_lintShape(key, entry));
}

function _lintKeys(key, entry) {
  const reds = [];
  for (const k of Object.keys(entry)) {
    if (k.startsWith('$')) continue; // `$xxx` 是给人看的注释项（这份表要求写清"为什么"）
    if (!EXPECTED_ENTRY_KEYS.has(k)) {
      reds.push(`期望表 ${key} 里有**机检不认识的项 "${k}"** —— 它不会生效，等于这一项没人查。`
        + `机检只认：${[...EXPECTED_ENTRY_KEYS].join(' / ')}（档位项写在 tiers 里面）`);
    }
  }
  return reds;
}

function _lintShape(key, entry) {
  const reds = [];
  for (const [name, want] of Object.entries(entry.tiers || {})) {
    if (!TIER_KEYS.has(name)) {
      reds.push(`期望表 ${key}.tiers 里有不认识的档位项 "${name}"（只认 ${[...TIER_KEYS].join(' / ')}）`);
    } else if (!TIER_VALUES.has(want)) {
      reds.push(`期望表 ${key}.tiers.${name} = "${want}" 不认识（只支持 required / optional / absent）`);
    }
  }
  if (!Number.isFinite(Number(entry.minSkillsInjected))) {
    reds.push(`期望表 ${key}.minSkillsInjected 不是个数（"${entry.minSkillsInjected}"）`);
  }
  if (!Array.isArray(entry.requiredTools) || entry.requiredTools.some((t) => typeof t !== 'string')) {
    reds.push(`期望表 ${key}.requiredTools 必须是工具名的数组`);
  }
  return reds;
}

function pickLine(expected, wanted) {
  const lines = expected.lines || {};
  if (wanted && lines[wanted]) {
    return { key: wanted, entry: mergeEntry(expected.default, lines[wanted]) };
  }
  if (wanted) {
    return {
      key: wanted,
      entry: expected.default ?? null,
      note: `期望表里没有 "${wanted}" 这一条线，按 default 判（**新增一条线就得在表里登记它该带什么**）`,
    };
  }
  const keys = Object.keys(lines);
  if (keys.length === 1) return { key: keys[0], entry: mergeEntry(expected.default, lines[keys[0]]) };
  return { key: 'default', entry: expected.default ?? null, note: '没指定线（--line <package>），按 default 判' };
}

/** 档位三态：required / optional / absent。返回 {red:[], warn:[], ok:[]}。 */
function checkManifestAgainstExpected(manifest, entry) {
  const reds = [], warns = [], oks = [];
  if (!entry) { reds.push('期望表里没有这条线的条目，也没有 default —— 无从判定该带什么'); return { reds, warns, oks }; }

  const tierChecks = entry.tiers || {};
  const readouts = {
    agentTier: () => manifest.agentTier.assembled && manifest.agentTier.wiredIntoApp,
    replicaTier: () => manifest.replicaTier.present,
  };
  const explain = {
    agentTier: () => `装配=${manifest.agentTier.assembled ? '已装配' : '未装配'}，接线=${manifest.agentTier.wiredIntoApp ? 'main.dart 已 override' : 'main.dart 未 override'}`,
    replicaTier: () => `档位在册=${manifest.replicaTier.registered}，灰度位=${manifest.replicaTier.flagKey}（应为 ${manifest.replicaTier.expectedFlagKey}），`
      + `shell 在册=${manifest.replicaTier.shellDeclared}，创建页路由=${manifest.replicaTier.shellRouted}`,
  };
  for (const [name, want] of Object.entries(tierChecks)) {
    const read = readouts[name];
    if (!read) continue; // 项名写错由 lintEntry 统一报（它扫全表，不只这一条线）
    const have = read();
    if (want === 'required') {
      if (have) oks.push(`档位 ${name}：带（${explain[name]()}）`);
      else reds.push(`档位 ${name}：**期望这条线带，构建输入里没有**（${explain[name]()}）—— 这就是"能力打包丢了"的形状`);
    } else if (want === 'absent') {
      if (have) reds.push(`档位 ${name}：**期望表说这条线本来就不带，构建输入里却有**（${explain[name]()}）`
        + ` —— 要么改 capability_expected.json 并写明为什么，要么把它从这条线摘掉；不许让表与现实各说一套`);
      else oks.push(`档位 ${name}：按期望表本来就不带（跳过，不算红 —— 这正是与"掉了"的区别）`);
    } else if (want === 'optional') {
      oks.push(`档位 ${name}：${have ? '带' : '没带'}（期望表标 optional，两种都不拦）`);
    }
    // 取值写错同样由 lintEntry 统一报，免得同一件事在两份判定里各红一次。
  }

  for (const t of entry.requiredTools || []) {
    const hit = manifest.tools.find((x) => x.name === t);
    if (!hit) reds.push(`必需工具 ${t}：**构建输入里根本没有这个工具名**（tools/*.dart 里没有哪个 builder 注册了它）`);
    else if (!hit.mounted) reds.push(`必需工具 ${t}：定义在 ${hit.definedIn}，但**装配侧没有任何调用点** —— 注册表里不会存在，模型看不见它`);
    else if (hit.mountedInCocreate === false) {
      reds.push(`必需工具 ${t}：装配侧有调用点，但伴创会话那个入参从没被递进来（条件 ${hit.gate}）—— 定义与注册都在，伴创那条路上就是挂不上`);
    } else oks.push(`必需工具 ${t}：在册（${hit.builder} ← ${hit.calledFrom.join(', ')}${hit.gate ? `，条件：${hit.gate}` : ''}）`);
  }
  // 在册但伴创挂不上的工具：不是红（它不是必需项），但必须**说出来**。
  // `catalog.lookup` 就是这一类：内置技能正文要求模型"用 catalog.lookup 返回的词出候选"，
  // 而装配处从没递那个入参 —— 技能在要求一件装配没给的能力，模型只能自己编词。
  for (const t of manifest.tools.filter((x) => x.mounted && x.mountedInCocreate === false)) {
    warns.push(`工具 ${t.name} 在伴创会话里挂不上（条件 ${t.gate} 的入参没被装配处递进来）—— 有技能正文指望它的话，那条技能就是空的`);
  }

  const minSkills = Number(entry.minSkillsInjected ?? 0);
  const injected = manifest.skills.injectedMin;
  if (injected === 0) {
    reds.push(`skills 注入数 = **0**：模型一个技能都看不见（内置集 ${manifest.skills.builtinCount} 条，`
      + `目录开关=${manifest.skills.defaultSkillsEnabled ? '开' : '关'}）—— 这条按老板点名的"能力真丢"判红`);
  } else if (injected < minSkills) {
    reds.push(`skills 注入数 ${injected} < 期望表要求的下限 ${minSkills}（内置清单：${manifest.skills.builtin.join(', ') || '空'}）`);
  } else {
    oks.push(`skills 注入数 = ${injected}（≥ 期望下限 ${minSkills}；内置：${manifest.skills.builtin.join(', ')}）`);
  }

  if (entry.requireServerSkillMerge) {
    if (manifest.skills.serverMerge.wired) {
      oks.push(`服务端技能目录（rank 150）有调用方：${manifest.skills.serverMerge.refreshCallers.join(', ')}`);
    } else {
      reds.push('服务端技能目录**没人拉**：`refreshSkills()` 全仓零调用方 ⇒ 模型永远只见 APK 内置那几条技能。'
        + '（今天查实的那条真丢：见 lib/features/agent/skills/agent_skills_refresh.dart）');
    }
  }
  if (entry.requireLiveSkillsCatalog) {
    if (manifest.skills.catalogLive) oks.push('技能目录是**每步现取**进 prompt（不是冻在装配那一刻的字符串）');
    else reds.push('技能目录被冻成装配时的字符串：`refreshSkills()` 拉回来的东西进不了模型看见的目录（"修了但看不见"那种）');
  }
  return { reds, warns, oks };
}

/** sidecar / 包体 / ledger 三方：身份与"清单是不是当前这份"。 */
function checkArtifact({ sidecarPath, apkPath, ledgerPath, manifest }) {
  const reds = [], warns = [], oks = [];
  // ⓪ 先认位置：**共用落地区（scratch）上那颗永远不是候选**。
  //    今天"同一颗 app-debug.apk 在两次拷贝之间被另一条线重编、装到机上缺我这轮代码"就死在这儿 ——
  //    内容判定当时是绿的，因为抓错了文件。所以这一条判**红**，不是提醒。
  const absApk = apkPath ? path.resolve(apkPath) : null;
  const absSc = sidecarPath ? path.resolve(sidecarPath) : null;
  if (absApk === SCRATCH_APK || absSc === `${SCRATCH_APK}.manifest.json`) {
    reds.push(`核验的是**共用落地区（scratch）**上的产物 ${rel(SCRATCH_APK)} —— 它由 gradle 硬编码、两条线共用，随时被另一条线重编。`
      + `本条线的权威产物在 ${rel(DEFAULT_APK)}（lineId=${LINE_ID}），校验/自证/装包**只认那颗**；scratch 上的东西只能移走、不能当产物。`);
  }
  if (!sidecarPath || !exists(sidecarPath)) {
    reds.push(`没有 sidecar（${sidecarPath || '(未给)'}）—— 没有自证块的产物一律不许上岗（--check 会把它移进 quarantine）`);
    return { reds, warns, oks, skip: true };
  }
  let sc;
  try { sc = JSON.parse(fs.readFileSync(sidecarPath, 'utf8')); }
  catch (e) { reds.push(`sidecar 不是合法 JSON：${rel(sidecarPath)} —— ${e.message}`); return { reds, warns, oks, skip: true }; }

  for (const f of SIDECAR_REQUIRED_FIELDS) {
    if (sc[f] === undefined || sc[f] === null || sc[f] === '' || sc[f] === 0) {
      reds.push(`sidecar 缺必备字段 ${f}（六项必备：${SIDECAR_REQUIRED_FIELDS.join('/')}）`);
    }
  }
  oks.push(`sidecar：${rel(sidecarPath)}`);

  // ① 身份形状与单调性（"装旧包"就是死在这两条上：同版本 -r 被静默跳过而 adb 照样回 Success）
  const vnStr = String(sc.versionName ?? '');
  const isLegacy = ID_RE_LEGACY.test(vnStr);
  if (!ID_RE.test(vnStr)) {
    reds.push(`versionName=${sc.versionName} 不合身份形状（新形状 ${ID_RE_CANON}；legacy ${ID_RE_LEGACY}）—— 这颗不是本入口编的，或 gradle 没吃到注入`);
  } else if (isLegacy) {
    // 旧产物继续收（它确实是本入口 2026-12-02 之前编的，ledger 里有它），但要说破它是上一时代的形状：
    // 换算法那一刻若把自己的历史判成"陌生"再 mv 走，就是拿刀砍自己上一轮。
    warns.push(`versionName=${vnStr} 是 **legacy 形状**（<git>-<12 位分钟戳>，号从墙上时钟派生）—— 认它是我们的，但 V1 之后不再派生这种身份；新构建应念 <git7>[-dirty]·<lineId>`);
    oks.push(`legacy 产物按其老规则验（versionCode*60 == epoch(12 位戳)，见 scripts/agent_build.sh --check）`);
  } else {
    if (TS_IN_ID.test(vnStr)) reds.push(`versionName=${vnStr} 里带 ≥8 位连续数字 —— **时间戳混进身份了**（V1 禁止：身份必须是内容的函数，不是构建的副产品）`);
    else oks.push(`versionName=${vnStr} 合 V1 身份形状（<git7>[-dirty]·<lineId>，里面没有时钟）`);
    // 新产物必须自证"这个号是从台账哪儿来的"，说不出来源的号就是有人在别处另算身份
    const src = String(sc.identitySource ?? '');
    if (!['reuse', 'mint', 'forced'].includes(src)) {
      reds.push(`sidecar 缺 identitySource（要 reuse|mint|forced）—— 说不出「这个号来自台账的哪一行」的产物不予采信`);
    } else oks.push(`sidecar.identitySource=${src}（versionCode 的来源，台账派生而非墙钟）`);
    const fp = String(sc.buildInputFingerprint ?? '');
    if (!/^[0-9a-f]{64}$/.test(fp)) {
      reds.push(`sidecar 缺 buildInputFingerprint（64 位十六进制）—— 没有它就没有「输入未变 ⇒ 不重编、不 mint」这件事，"一个 commit 三个版本号"就是这么来的`);
    } else oks.push(`sidecar.buildInputFingerprint=${fp.slice(0, 12)}…（复用判定与本轮现算的那份对得上才允许不重编）`);
  }

  const m = Number(sc.versionCode);
  if (!Number.isInteger(m) || m <= 0) {
    reds.push(`versionCode=${sc.versionCode} 不是正的整数 —— 号的单调性无从证明（V1：号是台账派生的确定性整数）`);
  } else if (exists(ledgerPath)) {
    const rows = fs.readFileSync(ledgerPath, 'utf8').split('\n')
      .filter((l) => l && !l.startsWith('#'))
      .map((l) => l.split('|'))
      .filter((c) => /^\d+$/.test(c[0] || ''))
      .map((c) => ({ m: Number(c[0]), vn: c[1], tag: c[4] }));
    const ms = [...new Set(rows.map((r) => r.m))];
    let prev = -1, back = null;
    for (const x of ms) { if (x <= prev && back === null) back = `${prev} → ${x}`; prev = x; }
    if (back) reds.push(`ledger 里 versionCode 出现倒退/重号（${back}）—— 同版本 -r 会被 PackageManager 静默跳过（V1：号从台账派生，就必须严格大于它之前的每一个号）`);
    const max = ms.length ? Math.max(...ms) : 0;
    if (m !== max) reds.push(`sidecar.versionCode=${m} 不是 ledger 里最大的那个（最大 ${max}）—— 这颗包比 ledger 上最新一轮旧，装上去就是"打包把能力弄丢"的错觉来源（V1 之下只有 --force-revision 会让同一身份出现更大的号，那种情况这颗就是被抬下去的旧版）`);
    const row = rows.find((r) => r.m === m);
    if (!row) reds.push(`ledger（${rel(ledgerPath)}）里没有 M=${m} 的记录 —— 没登记的号不许上岗`);
    else if (row.vn !== sc.versionName) reds.push(`ledger 说 M=${m} 的 versionName 是 ${row.vn}，sidecar 写的是 ${sc.versionName} —— 号与串不同源，一定有人在别处另算了身份`);
    else oks.push(`versionCode=${m} 严格大于上一轮，且在 ledger 里有「${m}|${row.vn}」记录`);
  } else if (exists(SHARED_LEDGER)) {
    warns.push(`本条线 ledger（${rel(ledgerPath)}）还没有，而共用历史账本在 ${rel(SHARED_LEDGER)} —— `
      + `跑一次唯一入口（bash scripts/agent_build.sh）它会自己把历史复制成 line-scoped 正账；在此之前单调性这条判不了（**是"没查"，不是"查过是绿的"**）`);
  } else {
    warns.push(`没有 ledger（${rel(ledgerPath)}）—— 单调性这条判不了（首次构建属正常，之后不该出现）`);
  }

  // ② 包体实测 sha256：文件名对、内容不对的那种，只能靠它
  if (apkPath && exists(apkPath)) {
    const actual = sha256(apkPath);
    if (actual !== sc.sha256) reds.push(`包体实测 sha256=${actual.slice(0, 12)}… 与 sidecar 说的 ${String(sc.sha256).slice(0, 12)}… 不一致 —— **内容被换过**，这颗不许装`);
    else oks.push(`sha256 与包体实测一致（${actual.slice(0, 12)}…）`);
    // 位置自证：sidecar 自己写了"我该躺在哪儿"（v2 起），现场不符就是漂移 —— 抓错文件的形状
    if (sc.authoritativePath && path.resolve(sc.authoritativePath) !== path.resolve(apkPath)) {
      reds.push(`位置漂移：sidecar 自证的权威位置是 ${sc.authoritativePath}，现场却在 ${path.resolve(apkPath)} —— 这颗不在它该躺的地方（共用 scratch 上的一律先当别人的）`);
    } else if (sc.authoritativePath) {
      oks.push(`位置自证：现场正是 sidecar 自证的权威位置（lineId=${sc.lineId || LINE_ID}）`);
    }
  } else if (apkPath && exists(SCRATCH_APK)) {
    warns.push(`权威产物 ${rel(apkPath)} 不存在，而共用落地区上倒是有颗 ${rel(SCRATCH_APK)} —— **别拿它当产物**（那是 gradle 落地区，两条线共用），重新走唯一入口出包`);
  } else {
    warns.push(`没有 apk 文件（${apkPath || '(未给)'}），只核了 sidecar 自己`);
  }

  // ③ 能力清单：sidecar 里那份必须等于**当下构建输入算出来的这一份**
  if (!sc.capability) {
    reds.push('sidecar 没有 capability 块 —— 裸 `flutter build`（或旧入口）出来的产物无法自证能力，按陌生产物处置');
  } else {
    const a = stripVolatile(sc.capability);
    const b = stripVolatile(manifest);
    const diff = deepDiff(a, b);
    if (diff.length) {
      reds.push(`sidecar.capability 与当前构建输入算出的清单不一致（${diff.length} 处）：`);
      for (const d of diff.slice(0, 12)) reds.push(`    · ${d}`);
      reds.push('  ⇒ 这颗包不是按现在这些源码编的（装旧包 / 编完又改过），或者构建输入在编完之后被动过。');
    } else {
      oks.push('sidecar.capability == 当前构建输入算出的能力清单（档位/工具/skills 全一致）');
    }
  }
  return { reds, warns, oks };
}

function stripVolatile(o) {
  if (!o || typeof o !== 'object') return o;
  if (Array.isArray(o)) return o.map(stripVolatile);
  const out = {};
  for (const [k, v] of Object.entries(o)) {
    if (['generatedAt', 'gitHead', 'sources'].includes(k)) continue; // 这三项随时间/工作区变，不进对账
    out[k] = stripVolatile(v);
  }
  return out;
}

function deepDiff(a, b, prefix = '', out = []) {
  const ta = a === null ? 'null' : Array.isArray(a) ? 'array' : typeof a;
  const tb = b === null ? 'null' : Array.isArray(b) ? 'array' : typeof b;
  if (ta !== tb) { out.push(`${prefix || '(root)'}: 类型不同 ${ta} vs ${tb}`); return out; }
  if (ta === 'object') {
    const keys = new Set([...Object.keys(a || {}), ...Object.keys(b || {})]);
    for (const k of [...keys].sort()) deepDiff(a?.[k], b?.[k], prefix ? `${prefix}.${k}` : k, out);
    return out;
  }
  if (ta === 'array') {
    const n = Math.max((a || []).length, (b || []).length);
    for (let i = 0; i < n; i++) deepDiff(a?.[i], b?.[i], `${prefix}[${i}]`, out);
    return out;
  }
  if (JSON.stringify(a) !== JSON.stringify(b)) out.push(`${prefix}: sidecar=${JSON.stringify(a)} ≠ 构建输入=${JSON.stringify(b)}`);
  return out;
}

// —————————————————————————— 自检：机检自己会不会假绿 ——————————————————————————
function selfTest() {
  console.log(head('自检：把一份"能力残缺"的清单喂进判定器，它必须报红'));
  const expected = loadExpected();
  const base = computeManifest();
  const entry = pickLine(expected, Object.keys(expected.lines || {})[0] ?? null).entry;
  const broken = structuredClone(base);
  broken.replicaTier = { ...broken.replicaTier, present: false, registered: false, shellRouted: false };
  broken.tools = broken.tools.filter((t) => t.name !== 'music.propose_generate');
  broken.skills = { ...broken.skills, injectedMin: 0, builtin: [], builtinCount: 0,
    serverMerge: { wired: false, refreshCallers: [], mergeCallers: [] } };
  broken.agentTier = { ...broken.agentTier, assembled: false };
  const { reds } = checkManifestAgainstExpected(broken, entry);
  // 第二腿（对照组）：期望表写明"这条线本来就不带复刻档"，且现场确实没有 —— 这一项**不许**报红。
  // 少了这条断言，判定器就会把"本来就没有"和"掉了"混判，而分不开这两件事正是期望表存在的全部理由。
  const legitAbsent = structuredClone(base);
  legitAbsent.replicaTier = { ...legitAbsent.replicaTier, present: false, registered: false, shellDeclared: false, shellRouted: false };
  const absentEntry = { ...entry, tiers: { ...(entry.tiers || {}), replicaTier: 'absent' } };
  const absentReds = checkManifestAgainstExpected(legitAbsent, absentEntry).reds.filter((r) => r.includes('replicaTier'));
  for (const r of absentReds) console.log('  ' + red(`（对照组失效）${r}`));
  if (absentReds.length) {
    console.log(red('判定器把"期望表说本来就不带"也判成了红 —— 分不开"本来就没有"与"掉了"，这张期望表就是多余的'));
    return 1;
  }
  console.log(green('判定器对"期望表写明本来就不带、现场也确实没有"不给红（与"掉了"分得开）'));

  const mustHit = ['档位', '必需工具', 'skills 注入数', 'refreshSkills'];
  const missed = mustHit.filter((k) => !reds.some((r) => r.includes(k)));
  for (const r of reds) console.log('  ' + red(r));
  if (missed.length) {
    console.log(red(`判定器没能在残缺清单上报出这些项：${missed.join(' / ')} —— 机检自己变成假绿了，这比没有机检更坏`));
    return 1;
  }
  console.log(green(`判定器在残缺清单上报出 ${reds.length} 条红（缺档位 / 缺必需工具 / skills 为 0 / 下发没人拉，四类都咬到了）`));

  // ────────────────────────────────────────────────────────────────────────────
  // 档 5（V1）：身份是**内容的函数** —— 同一份内容重复派生必须逐字一样，且身份里不许出现时间戳。
  // 调的是 scripts/mb_apk_identity.sh 这个唯一真源（bash 那份），**不在这里另算一遍** ——
  // 在这儿另算一次，"机检绿而构建侧另算了一套"那种自相矛盾就又回来了（今天三个版本号的本体）。
  // ────────────────────────────────────────────────────────────────────────────
  console.log(head('自检（V1）：同一份内容重复派生身份 ⇒ 必须逐字一样；身份里出现时间戳 ⇒ 必须咬'));
  // 红字一律走 stderr（与闸门脚本一个口径），所以成败两条路都必须把 stdout+stderr 一起收回来判。
  const sh = (args, input, env) => {
    // input 缺省必须给 **空串**，不能留 undefined：undefined 时 node 会把子进程 stdin 挂成一根**没人关的管道**，
    // 被调的 bash 里只要有任何东西读 stdin，这个闸门就**永久挂死**（2026-12-02 实测：`node scripts/
    // verify_capability_manifest.mjs` 卡 20 分钟不返回，只能 kill；当时并发在跑 adb 装包，但根因是这根管道 ——
    // 一道会挂死的闸门等于一道会被跳过的闸门，所以顺手加 timeout：卡住也必须是**红**，不许是"没跑完"）。
    const r = spawnSync('bash', args, {
      cwd: ROOT, encoding: 'utf8', input: input ?? '', timeout: 180000,
      env: { ...process.env, ...(env || {}) },
    });
    if (r.error) return { rc: 127, out: String(r.error.message) };
    if (r.signal) return { rc: 124, out: `子进程被 ${r.signal} 打断（超时 180s，判红处理）\n${r.stdout || ''}${r.stderr || ''}` };
    return { rc: r.status ?? 1, out: `${r.stdout || ''}${r.stderr || ''}` };
  };
  const idArgs = (dirty) => [IDENTITY_SH, 'identity', ROOT, dirty, LINE_ID, DEFAULT_LEDGER, SHARED_LEDGER];
  const a1 = sh(idArgs('0')), a2 = sh(idArgs('0')), aDirty = sh(idArgs('1'));
  const grab = (out, key) => (out.match(new RegExp('^' + key + '=(.*)$', 'm')) || [])[1] || '';
  if (a1.rc !== 0 || a2.rc !== 0) {
    console.log(red(`身份派生跑不起来（rc=${a1.rc}/${a2.rc}）：\n${a1.out || a2.out}`)); return 1;
  }
  if (a1.out !== a2.out) {
    console.log(red('同一份内容两次派生身份**不一样** —— 说明身份里还藏着时钟（今天一个 commit 连出三个号就是这么来的）：'));
    console.log(a1.out.split('\n').map((l) => '    A| ' + l).join('\n') + '\n' + a2.out.split('\n').map((l) => '    B| ' + l).join('\n'));
    return 1;
  }
  const idClean = grab(a1.out, 'versionName'), idDirty = grab(aDirty.out, 'versionName');
  const vcClean = grab(a1.out, 'versionCode');
  if (!ID_RE_CANON.test(idClean)) { console.log(red(`派生出的身份不合 V1 形状：'${idClean}'（应匹配 ${ID_RE_CANON}）`)); return 1; }
  if (TS_IN_ID.test(idClean)) { console.log(red(`派生出的身份里带 ≥8 位连续数字（时间戳混进身份，V1 禁止）：'${idClean}'`)); return 1; }
  if (!/^[0-9]+$/.test(vcClean) || Number(vcClean) <= 0) { console.log(red(`派生出的 versionCode 不是正整数：'${vcClean}'`)); return 1; }
  if (!/-dirty·/.test(idDirty) && !/-dirty\+[0-9a-f]{6}·/.test(idDirty)) {
    console.log(red(`dirty=1 时身份没带 -dirty（V4 的第一半就废了）：'${idDirty}'`)); return 1;
  }
  console.log(green(`同一份内容两次派生逐字一样：${idClean} / versionCode=${vcClean}（身份里无时钟）；dirty=1 ⇒ ${idDirty}`));

  // ── V1 补（2026-12-02 二稿，lead 拍板「取更硬的那一种」）：脏身份必须并上构建输入指纹前 6 位，
  //    且**内容变了身份就变、同内容重跑仍复用**。这两条都是拿唯一真源（bash 那份）当场跑的，不在这里另算。
  //    为什么值得机检：今天实测同一身份 `8098209-dirty·agent`/同一个号 29936680 底下躺过两份字节
  //    （a94b70ab → 504ade4b），「我的」那一格两版**完全同名** —— 人工验收机拿到哪一颗没人知道。
  //    这病不许靠 --force-revision 手工抬号遮：那是事后补救，屏上照样同名。
  console.log(head('自检（V1 补）：脏身份并 +fp6 —— 内容变了身份就变，同内容重跑仍复用，没指纹就不许发身份'));
  const bashSrc = (body) => sh(['-c', `source '${IDENTITY_SH}' >/dev/null 2>&1; ${body}`]);
  const idD1 = bashSrc(`mb_identity_of 8098209 1 agent ${'a'.repeat(64)}`);
  const idD2 = bashSrc(`mb_identity_of 8098209 1 agent ${'b'.repeat(64)}`);
  const idDsame = bashSrc(`mb_identity_of 8098209 1 agent ${'a'.repeat(64)}`);
  const idNoFp = bashSrc(`mb_identity_of 8098209 1 agent`);
  const idCleanWithFp = bashSrc(`mb_identity_of 8098209 0 agent ${'a'.repeat(64)}`);
  const idShortFp = bashSrc(`mb_identity_of 8098209 1 agent 4449034`);
  const one = (r) => (r.out || '').trim().split('\n').pop() || '';
  if (idD1.rc !== 0 || idD2.rc !== 0) { console.log(red(`脏身份带指纹派生失败：\n${idD1.out}${idD2.out}`)); return 1; }
  if (!/-dirty\+[0-9a-f]{6}·[A-Za-z0-9][A-Za-z0-9._-]{0,31}$/.test(one(idD1))) {
    console.log(red(`脏身份没并上构建输入指纹前 6 位（V1 补禁止）：'${one(idD1)}' —— 屏上分不出两份字节就是今天那个病`)); return 1;
  }
  if (one(idD1) === one(idD2)) { console.log(red(`**内容变了身份却没变**：指纹 aaaa… 与 bbbb… 派生出同一个身份 '${one(idD1)}' —— 这就是"同一身份两颗字节"的成因，V1 补判红`)); return 1; }
  if (one(idD1) !== one(idDsame)) { console.log(red(`同一份内容（同指纹）两次派生不一样（'${one(idD1)}' / '${one(idDsame)}'）—— 复用腿被写坏了`)); return 1; }
  if (idNoFp.rc === 0) { console.log(red('脏构建**没给指纹**竟然派生出身份（' + one(idNoFp) + '）—— 等于允许"屏上同名两版"重新出现，判红')); return 1; }
  if (!/V1 补|构建输入指纹/.test(idNoFp.out)) { console.log(red('脏构建缺指纹虽然拒了，但红字没说清是 V1 补这条（现场没人知道怎么修）：\n' + idNoFp.out)); return 1; }
  if (idCleanWithFp.rc !== 0 || one(idCleanWithFp).includes('+')) {
    console.log(red(`干净构建**不该**并指纹（内容就是那个 commit，并了会因构建机差异长出多个身份）：rc=${idCleanWithFp.rc} '${one(idCleanWithFp)}'`)); return 1;
  }
  if (idShortFp.rc === 0) { console.log(red('指纹长度不合（7 位）竟然被接受：' + one(idShortFp) + ' —— 形状护栏漏了')); return 1; }
  console.log(green(`  内容变了身份就变：${one(idD1)} ≠ ${one(idD2)}；同指纹重跑逐字一样；没指纹 ⇒ 当场拒发（红字见上）；干净构建不并指纹`));
  if (!/-dirty\+[0-9a-f]{6}·/.test(idDirty)) {
    console.log(red(`构建侧（CLI）脏身份没带 +fp6（只在这个仓库脏的时候才看得见，现在工作区是脏的就该带）：'${idDirty}'`)); return 1;
  }

  // ────────────────────────────────────────────────────────────────────────────
  // 档 6（V4）：dirty 就是脏 —— 脏包默认必须被拒装，MB_ALLOW_DIRTY=1 才放行且必须申报。
  // ────────────────────────────────────────────────────────────────────────────
  console.log(head('自检（V4）：脏包默认拒装；MB_ALLOW_DIRTY=1 才放行（且日志里必须"申报"）'));
  const idBase = idClean.replace(/-dirty·/, '·');
  // V4 的输入用**本轮真实派生出来的那颗脏身份**（现在它带 +fp6），不再手拼一个旧的无指纹形状 ——
  // 拿旧形状测 V4，测的是"旧形状还认不认"，测不到"真要在机上装的那颗会不会被拦"。
  const idDirtyForV4 = /-dirty\+[0-9a-f]{6}·/.test(idDirty) ? idDirty : `${idBase.replace(/·.*/, '')}-dirty·${LINE_ID}`;
  const denied = sh([IDENTITY_SH, 'install-allowed', idDirtyForV4, '3'], undefined, { MB_ALLOW_DIRTY: '' });
  if (denied.rc === 0) { console.log(red('V4 失效：身份带 -dirty 且 gitDirty=3，install-allowed 竟然放行了 —— 脏包能直接上老板点名的机器')); return 1; }
  if (!/V4 拒装/.test(denied.out) || !/MB_ALLOW_DIRTY/.test(denied.out)) {
    console.log(red('V4 拒装了但没说清逃生口（红字里要出现 MB_ALLOW_DIRTY 与"申报"），现场没人知道怎么合法放行：\n' + denied.out)); return 1;
  }
  const allowed = sh([IDENTITY_SH, 'install-allowed', idDirtyForV4, '3'], undefined, { MB_ALLOW_DIRTY: '1' });
  if (allowed.rc !== 0 || !/【申报】/.test(allowed.out)) { console.log(red('MB_ALLOW_DIRTY=1 没有"放行 + 申报"两件事都做：\n' + allowed.out)); return 1; }
  const cleanPass = sh([IDENTITY_SH, 'install-allowed', idBase, '0'], undefined, { MB_ALLOW_DIRTY: '' });
  if (cleanPass.rc !== 0) { console.log(red('干净身份（无 -dirty、gitDirty=0）被 V4 误拦 —— 这条会把正常构建一起堵死：\n' + cleanPass.out)); return 1; }
  console.log(green('脏包被拒（红字含 MB_ALLOW_DIRTY），MB_ALLOW_DIRTY=1 放行且打了【申报】，干净包不误拦'));

  // ── 档 6.5（V4 补，2026-12-02 lead 拍板「判据钉在要装的那颗包上」）───────────────────
  //   今天实测：包是干净树编的（身份不带 -dirty），随后只改了一个**脚本**文件 ⇒ 树变脏 ⇒ 老判据把这颗
  //   与 HEAD 逐字相同的干净包也拦在机外；人为了装机去用 MB_ALLOW_DIRTY=1，日志里就留下一条**说谎的【申报】**。
  //   所以 V4 的豁免必须钉在包体上，三条机器查全等才放行；这里用 fixture 把每一条都单独钉住 ——
  //   特别是「读不到 buildInputFingerprint」必须算**不相等**（读不到当相等 = 假绿）。
  console.log(head('自检（V4 补）：豁免钉在包体 —— 身份/指纹任一条对不上就不豁免；读不到指纹算不相等'));
  {
    const fs2 = fs;
    const dir = path.join(ROOT, 'tmp', 'v4gate-fixture');   // **固定目录**反复覆盖，不留一堆一次性目录
    fs2.mkdirSync(dir, { recursive: true });
    const mk = (name, obj) => {
      const apk = path.join(dir, name);
      fs2.writeFileSync(apk, 'not-a-real-apk');                       // 谓词只查文件在不在 + 读旁边 sidecar，不比字节
      fs2.writeFileSync(`${apk}.manifest.json`, JSON.stringify(obj));
      return apk;
    };
    const FPX = 'a'.repeat(64);
    const cleanApk = mk('clean.apk', { versionName: `4f350d2·${LINE_ID}`, versionCode: 1, sha256: 'x', buildInputFingerprint: FPX });
    const dirtyApk = mk('dirty.apk', { versionName: `4f350d2-dirty+${FPX.slice(0, 6)}·${LINE_ID}`, versionCode: 1, sha256: 'x', buildInputFingerprint: FPX });
    const nofpApk = mk('nofp.apk', { versionName: `4f350d2·${LINE_ID}`, versionCode: 1, sha256: 'x' });
    const wantClean = `4f350d2·${LINE_ID}`;
    const ex = (apk, want, fp) => sh([IDENTITY_SH, 'v4-exempt', apk, want, fp], undefined, {});
    const okExempt = ex(cleanApk, wantClean, FPX);
    if (okExempt.rc !== 0) { console.log(red('该豁免的没豁免（干净身份 + 指纹逐字相等）—— 这条会把"脏的是脚本"继续当成"脏的是包体"，正常构建装不了：\n' + okExempt.out)); return 1; }
    if (!/V4 豁免/.test(okExempt.out)) { console.log(red('豁免生效却没打出「V4 豁免」字样 —— 装机的人看不见判据走了哪条：\n' + okExempt.out)); return 1; }
    const cases = [
      ['身份带 -dirty 的身份永不豁免', ex(dirtyApk, `4f350d2-dirty+${FPX.slice(0, 6)}·${LINE_ID}`, FPX), '带 -dirty'],
      ['指纹不等 ⇒ 不豁免（改了构建输入就得重编，别拿旧包冒充）', ex(cleanApk, wantClean, 'b'.repeat(64)), '不豁免'],
      ['HEAD 一动 ⇒ 期望身份对不上 ⇒ 不豁免', ex(cleanApk, `9999999·${LINE_ID}`, FPX), '不豁免'],
      ['sidecar 没有 buildInputFingerprint ⇒ **读不到算不相等**，不豁免', ex(nofpApk, wantClean, FPX), '不豁免'],
      ['身份形状非法（没有 ·lineId）⇒ 不豁免', ex(cleanApk, '4f350d2', FPX), '不豁免'],
    ];
    for (const [label, r, must] of cases) {
      if (r.rc === 0) { console.log(red(`该拒的没拒：${label} —— 豁免判据漏了，脏包能顶着"豁免"上机`)); return 1; }
      if (!r.out.includes(must)) { console.log(red(`${label} 拒了但红字里没有「${must}」，现场看不出为什么：\n${r.out}`)); return 1; }
    }
    console.log(green('五条都按预期：只有"身份逐字 == 当前 HEAD 该有的干净身份 ∧ sidecar 指纹 == 本轮现算"才豁免；读不到指纹一律算不相等'));
    // 说谎申报的正向判据在这里也钉一颗钉子：**屏上身份不带 -dirty 时，谓词不能顺手把【申报】放出来**。
    // （申报本身由 install-allowed 那条打；这里验的是"豁免路径根本不去调它"，所以豁免生效的输出里不许出现申报字样。）
    if (/【申报】|装的是脏包/.test(okExempt.out)) {
      console.log(red('豁免路径里冒出了【申报】—— 屏上身份不带 -dirty 却说装的是脏包，申报在说谎（契约禁止）：\n' + okExempt.out)); return 1;
    }
    console.log(green('豁免路径不打【申报】—— 屏上身份不带 -dirty 时，日志不会说"装的是脏包"（【申报】不许说谎）'));
  }

  // ────────────────────────────────────────────────────────────────────────────
  // 档 7 / 档 8（V3）：**per-user 判档 —— 存在性以实物为前提**（实物禁令，与 V1/V2 同级）。
  //   实物 = tmp/evidence/<机>-<身份>/dumpsys-peruser.txt（`adb … shell dumpsys package <pkg>` 原样重定向）。
  //   实物不在 ⇒ 这两档**不许存在**，并且必须明打明写「per-user 判档：未做（缺 dumpsys-peruser.txt 实物）」，
  //   绝不静默 rc=0 让下一轮读成"过了"。（`--self-test` rc=0 只证明**已有档没退化**，不证明新档存在。）
  //   喂进去的是**那份实物**（含两种形状的回归都从它的字节里变形派生），不是我照着记忆敲的字面串。
  // ────────────────────────────────────────────────────────────────────────────
  console.log(head('自检（V3）：per-user 判档 —— 喂真实物；缺实物就明写"未做"，不静默绿'));
  let peruserState = '未做';
  const ev = pickPeruserEvidence();
  if (!ev) {
    console.log(amber('per-user 判档：**未做（缺 dumpsys-peruser.txt 实物）**'));
    console.log(amber('  按实物禁令：没有那份原样落盘的 dumpsys，那条判词与这两档都**不许存在**。'));
    console.log(amber('  本轮 --self-test 的 rc=0 只代表"已有档没退化"，**不代表 per-user 那条查过了**。'));
    peruserState = '未做（缺 dumpsys-peruser.txt 实物）';
  } else {
    const text = fs.readFileSync(ev, 'utf8');
    const fu = (text.match(/^###\s*前台用户[^：]*：\s*(\d+)\s*$/m) || [])[1];
    const target = (text.match(/adb 目标：(\S+)/) || [])[1] || 'evidence-target';
    const pkg = (text.match(/包名：(\S+)/) || [])[1] || 'com.musicbox.musicbox.agent';
    if (!fu) { console.log(red(`实物里没写清前台用户（缺"### 前台用户…：<n>"那行）：${rel(ev)} —— 自测不猜用户号，判红`)); return 1; }
    const kv = (out) => Object.fromEntries(out.trim().split('\n').filter(Boolean).map((l) => { const i = l.indexOf('='); return [l.slice(0, i), l.slice(i + 1)]; }));
    const parsed = kv(sh([IDENTITY_SH, 'peruser', '-', fu], text).out);
    console.log(`  实物：${rel(ev)}｜adb 目标=${target}｜包名=${pkg}｜前台 User=${fu}`);
    console.log(`  解析实况：seen=${parsed.seen} fields=${parsed.fields} installed=${parsed.installed} notLaunched=${parsed.notLaunched} shape=${parsed.shape}`);
    if (parsed.seen !== '1' || parsed.fields !== '1' || !['true', 'false'].includes(parsed.installed)) {
      console.log(red(`V3 档一失效：这份实物里读不出前台 User ${fu} 的安装态（seen/fields/installed=${parsed.seen}/${parsed.fields}/${parsed.installed}）`));
      console.log(red('  要么这份 dumpsys 里根本没有带 installed= 的 User 块，要么解析器吃不下这台（Android 版本）的形状 —— 判红，不许当"没这回事"')); return 1;
    }
    if (!['single-line', 'block'].includes(parsed.shape)) { console.log(red(`解析出的形状不认识：${parsed.shape}`)); return 1; }
    console.log(green(`V3 档一过了：真实物被吃下（形状=${parsed.shape}，installed=${parsed.installed}）`));

    // 档 8：把实物**改成"前台用户没装上"**的三种形态，判词必须红，且必须只打印处置命令
    const userLineRe = new RegExp(`^(\\s*)User ${fu}:(.*)$`, 'm');
    const hit = text.match(userLineRe);
    // 两类变形分开跑：**红字回归**（把 installed 掰成 false / 整块删掉 ⇒ 必须红）与
    // **形状回归**（同一批字段换一种排版 ⇒ 必须**仍然绿**且解析出的 shape 变成另一种、installed 一字不变）。
    // 2026-12-02 被真实物咬出来的一件事：原来两类混在一个数组里一律要求"判红"，于是拿装成功之后的实物
    // （installed=true）做"单行→块状"的形状变形时，判词是绿的 ⇒ 自测把自己的错期望当成了机检红。
    // 形状那一类**本来就该绿**（它验的是"两种形状都吃得住"，不是"这台没装"）—— 期望写错就是假红，
    // 而假红会让人开始无视红字，和假绿一样坏。
    let mutations = [];
    let shapeMutations = [];
    if (hit && /installed=/.test(hit[0])) {
      mutations.push(['把 installed 改成 false', (t) => t.replace(userLineRe, (mm, sp) => `${sp}User ${fu}: installed=false notLaunched=true`)]);
      // 块状式（Android 13+ 的写法）：**由这份实物的同一批字节变形派生**，不是我手敲的字面串。
      //   K90 现场是单行式；块状这一支必须同样咬得住，否则拿到 Android 13 的机器上就是假绿。
      const fields = (hit[0].match(/(installed|notLaunched|stopped|dataDir)=[^ \t]*/g) || []).filter((x) => !/installed=false/.test(x));
      const blockForm = `${hit[1]}User ${fu}:\n${hit[1]}  ${fields.join('\n' + hit[1] + '  ')}`;
      shapeMutations.push(['单行式 → 块状式（同一批字段，Android 13+ 的写法）', (t) => t.replace(userLineRe, blockForm), 'block']);
      mutations.push(['删掉整个 User 块', (t) => t.replace(userLineRe, '')]);
    } else {
      // 实物本来就是块状式：反手合成单行式，再演两种红
      const blockRe = new RegExp(`^(\\s*)User ${fu}:[\\s]*$`, 'm');
      const bh = text.match(blockRe);
      if (!bh) { console.log(red(`这份实物两种形状都不像（既没有带字段的 User ${fu}: 单行，也没有孤行 User ${fu}:）—— 判红`)); return 1; }
      const fields = (text.match(/(installed|notLaunched|stopped|dataDir)=[^ \t]*/g) || []);
      shapeMutations.push(['块状式 → 单行式（同一批字段收进一行）', (t) => t.replace(blockRe, (mm, sp) => `${sp}User ${fu}: ${fields.join(' ')}`), 'single-line']);
      mutations.push(['把 installed 改成 false', (t) => t.replace(/installed=true/g, 'installed=false')]);
      mutations.push(['删掉整个 User 块', (t) => t.replace(new RegExp(`^\\s*User ${fu}:.*$`, 'gm'), '')]);
    }
    const judgeGreen0 = sh([IDENTITY_SH, 'peruser-judge', '-', fu, target, pkg, 'self-test'], text).rc === 0;
    let redsFound = 0;
    for (const [label, fn] of mutations) {
      const mutated = fn(text);
      const j = sh([IDENTITY_SH, 'peruser-judge', '-', fu, target, pkg, 'self-test'], mutated);
      const printedCmd = `pm install-existing --user ${fu} ${pkg}`;
      if (j.rc === 0) {
        console.log(red(`V3 档二失效：把实物变形成「${label}」之后判词还是绿的 —— 这就是"三项全绿而前台跑不起来"的老盲区`)); return 1;
      }
      if (!j.out.includes(printedCmd)) { console.log(red(`「${label}」红了但没打出可复制的处置命令（要含：${printedCmd}）`)); return 1; }
      if (!/绝不执行|只打印/.test(j.out)) { console.log(red(`「${label}」红了但没说破"只打印不执行"（状态归人改这条纪律必须在红字里）`)); return 1; }
      console.log(green(`  变形「${label}」⇒ 判红，且打出了「只打印、绝不执行」的 ${printedCmd}`));
      redsFound++;
    }
    // 形状回归：必须**绿**、必须换成另一种 shape、installed/notLaunched 必须与原件一字不变
    let shapesFound = 0;
    for (const [label, fn, wantShape] of shapeMutations) {
      const mutated = fn(text);
      const p2 = kv(sh([IDENTITY_SH, 'peruser', '-', fu], mutated).out);
      const j2 = sh([IDENTITY_SH, 'peruser-judge', '-', fu, target, pkg, 'self-test'], mutated);
      const okInstalled = p2.installed === parsed.installed && p2.notLaunched === parsed.notLaunched;
      if (p2.shape !== wantShape) {
        console.log(red(`形状回归失效：「${label}」解析成 shape=${p2.shape}，期望 ${wantShape} —— 只吃一种形状的解析器拿到另一种机型就是假绿`)); return 1;
      }
      if (!okInstalled) {
        console.log(red(`形状回归失效：「${label}」换排版把字段读错了（installed ${parsed.installed}→${p2.installed} / notLaunched ${parsed.notLaunched}→${p2.notLaunched}）`)); return 1;
      }
      // 判词结论也必须与原件一致：原件绿 ⇒ 换排版还得绿；原件红 ⇒ 换排版还得红（不许换种写法就翻绿）
      if ((j2.rc === 0) !== (judgeGreen0)) {
        console.log(red(`形状回归失效：「${label}」换了个排版判词就翻了向（原件 ${judgeGreen0 ? '绿' : '红'} → 换形后 ${j2.rc === 0 ? '绿' : '红'}）—— 判词依赖排版，就是假绿的入口`)); return 1;
      }
      console.log(green(`  形状「${label}」⇒ shape=${p2.shape}，installed/notLaunched 一字不变（${p2.installed}/${p2.notLaunched}），判词不翻向`));
      shapesFound++;
    }
    if (redsFound < 2) { console.log(red(`per-user 红字变形只跑了 ${redsFound} 种（要求 ≥2：installed=false 与 整块删除）—— 覆盖面不够，判红`)); return 1; }
    if (shapesFound < 1) { console.log(red('per-user 形状变形一种都没跑（要求 ≥1：单行式 ↔ 块状式互换）—— 只吃过一种形状的解析器不算吃过两种')); return 1; }
    peruserState = `已做（实物 ${rel(ev)}，前台 User ${fu}，原件形状 ${parsed.shape}、installed=${parsed.installed}；红字变形 ${redsFound} 种 + 形状互换 ${shapesFound} 种）`;
  }
  console.log(head('这份 --self-test rc=0 到底证明了什么 / 没证明什么'));
  console.log(`  · 已证明：能力清单判定器的四类红 + 对照组、V1 身份同源性、V4 脏包拒装还在咬人。`);
  console.log(`  · per-user 判档：${peruserState}`);
  if (peruserState.startsWith('未做')) {
    console.log(amber('  ⇒ 请注意：rc=0 **不等于** per-user 那条查过了 —— 那是"没查"，不是"查过是绿的"。'));
  }
  return 0;
}

// —————————————————————————— CLI ——————————————————————————
function parseArgs(argv) {
  const a = { mode: 'check', apk: DEFAULT_APK, sidecar: null, ledger: DEFAULT_LEDGER, line: null, noArtifact: false };
  for (let i = 0; i < argv.length; i++) {
    const v = argv[i];
    switch (v) {
      case '--emit': a.mode = 'emit'; break;
      case '--self-test': a.mode = 'self-test'; break;
      case '--no-artifact': a.noArtifact = true; break;
      case '--apk': a.apk = argv[++i]; break;
      case '--sidecar': a.sidecar = argv[++i]; break;
      case '--ledger': a.ledger = argv[++i]; break;
      case '--line': a.line = argv[++i]; break;
      // --line-id 只用来换"哪条线的权威目录"（与 MB_LINE_ID 同义）；换 id 不等于可以认 scratch 那颗
      case '--line-id': {
        const id = argv[++i] || '';
        if (!/^[A-Za-z0-9][A-Za-z0-9._-]{0,31}$/.test(id)) fail(`非法 --line-id：'${id}'`, 2);
        const dir = path.join(APK_DIR, id);
        a.apk = path.join(dir, 'app-debug.apk'); a.ledger = path.join(dir, '.mb-identity.ledger');
        break;
      }
      case '-h': case '--help': a.mode = 'help'; break;
      default: fail(`未知参数：${v}（--help 看用法）`, 2);
    }
  }
  if (!a.sidecar) a.sidecar = `${a.apk}.manifest.json`;
  return a;
}

const HELP = `用法：
  node scripts/verify_capability_manifest.mjs [--apk <权威apk>] [--sidecar <p>] [--ledger <p>] [--line <package>] [--line-id <id>]
  node scripts/verify_capability_manifest.mjs --emit
  node scripts/verify_capability_manifest.mjs --self-test

缺省核验的是**本条线的权威产物**（lineId 取 MB_LINE_ID，缺省 agent）：
  ${DEFAULT_APK}
  sidecar 同名 .manifest.json；ledger ${DEFAULT_LEDGER}
共用落地区 ${SCRATCH_APK} 是 gradle 硬编码、两条线共用的 scratch —— **拿它当产物直接判红**，
它只许被唯一入口 mv 走（永不 rm）。

机检项（红 = 非零退出）：
  · 期望表 required 的档位（智能体 / 复刻）在构建输入里没有 —— 与"这条线本来就不带"分开判（absent 不算红）；
  · 必需工具（knowledge.web_search / agent.ask_user / music.propose_generate）没有装配调用点；
  · skills 注入数为 0，或低于期望表下限；
  · 服务端技能目录（rank 150）没有调用方（refreshSkills 零调用方那条真丢）；
  · 技能目录冻在装配那一刻（拉回来也进不了 prompt）；
  · versionName 不合身份形状、versionCode 不比 ledger 上一轮大、与 ledger 的号串不同源；
  · 包体 sha256 与 sidecar 不符；sidecar.capability 与当前构建输入算出的清单不符、或根本没有 capability 块；
  · 核验的是共用 scratch 上的那颗，或 sidecar.authoritativePath 与现场位置不符（位置漂移）。`;

function main() {
  const a = parseArgs(process.argv.slice(2));
  if (a.mode === 'help') { console.log(HELP); return 0; }
  const manifest = computeManifest();
  if (a.mode === 'emit') { process.stdout.write(JSON.stringify(manifest) + '\n'); return 0; }
  if (a.mode === 'self-test') return selfTest();

  const expected = loadExpected();
  const line = pickLine(expected, a.line);
  let fails = 0;
  const report = ({ reds = [], warns = [], oks = [] }, title) => {
    console.log(head(title));
    for (const r of reds) { console.log('  ' + red(r)); }
    for (const w of warns) console.log('  ' + amber(w));
    for (const o of oks) console.log('  ' + green(o));
    fails += reds.length;
  };

  console.log(`${C.b}· 能力清单机检${C.z} ｜ 线=${line.key} ｜ git=${manifest.gitHead.slice(0, 7)} ｜ 构建输入 ${manifest.sources.tierConfig}`);
  // 期望表自己也是被检对象：它写错一项就静默少查一项，那正是假绿最好长出来的地方。
  const tableReds = [...lintEntry('default', expected.default)];
  for (const [k, v] of Object.entries(expected.lines || {})) {
    tableReds.push(...lintEntry(`lines["${k}"]`, v, mergeEntry(expected.default, v)));
  }
  if (tableReds.length) {
    console.log(head('期望表 lint'));
    for (const r of tableReds) console.log('  ' + red(r));
    fails += tableReds.length;
  }
  if (line.note) console.log('  ' + amber(line.note));
  if (!line.entry) console.log('  ' + amber('期望表没有这条线的 default 条目 —— 只核产物，不核"该带什么"'));

  report(checkManifestAgainstExpected(manifest, line.entry), '构建输入（装配现场）：档位 / 工具 / skills');
  const artifact = a.noArtifact
    ? { reds: [], warns: ['按 --no-artifact 跳过产物核对（只核构建输入）'], oks: [] }
    : checkArtifact({ sidecarPath: exists(a.sidecar) ? a.sidecar : null, apkPath: a.apk, ledgerPath: a.ledger, manifest });
  report(artifact, '产物 sidecar：身份 / 包体 / 能力清单三方一致');

  console.log('');
  if (fails === 0) {
    console.log(green('能力齐：这颗包带的档位、工具、技能与期望表一致，且 sidecar 的自证与构建输入对得上。'));
    return 0;
  }
  console.log(red(`能力不齐：${fails} 项红 —— 这一轮不许上岗（构建入口会把它移进 quarantine，不会 rm）`));
  return 1;
}

process.exit(main());
