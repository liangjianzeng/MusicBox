// AI 写词（契约 v5.11，2026-11-30 追加）。
//
// 由来（真机 2026-11-30，发起人原话「否则 AI 能力白做的么」）：复刻档走意图卡出歌，
// 而意图卡这条链**从来没往派单载荷里塞过歌词**（`generateIntentInternal` 的参数白名单里
// 就没有 lyrics）。于是「人声演唱」+ 没歌词 = 执行器按 v5.6.14 如实改成纯音乐，
// 用户点了人声、等了半天、拿到一首没人唱的歌，只会以为是自己的问题。
//
// 两条纪律决定了这个文件的形状：
//  ① **承诺 ↔ 能力对账**（契约 v5.6.14 / V40-⑤）：界面敢写「自动写词」，服务端就必须真能出词。
//     本模块存在本身就是那条判词的放行条件，所以它必须真调 LLM、真出带 [Verse]/[Chorus] 的词，
//     并由 V41 的判词验「真能出词」，不是挂个空函数骗过闸门。
//  ② **LLM 是增强，不是依赖**（承 v5.7.4 同一口径）：端点不可达 / 超时 / 出废词 / 命中词库
//     一律返回 null，让调用方把歌词留空 —— 执行器那条「没歌词就别拿 instrumental:false 骗引擎，
//     如实按纯音乐发并落 meta.vocal」的护栏继续兜底。写词失败**不许**把整次出歌打挂，
//     也不许假装"AI 写过了"。
'use strict';
const P = require('./intent');   // chatCompletion / extractJson：全仓唯一 LLM 客户端入口
const U = require('../core/util');
const config = require('../config');
const rules = require('../core/rules');

const SYSTEM = '你是中文流行歌词作者。按给定的主题、情绪、曲风与质感，写一首**能唱**的中文歌词。\n' +
  '输出严格 JSON（不解释、不用 Markdown 围栏）：{"title":"八字以内歌名","lyrics":"[Verse]\\n…\\n[Chorus]\\n…"}\n' +
  '规则：\n' +
  '1. 必须带段落标记 [Verse] 与 [Chorus]（可加 [Bridge]），每段 2–6 行，全篇 8–24 行。\n' +
  '2. 只写歌词与段落标记，不写创作说明、不写"以下是歌词"这类话，不押韵也别硬凑口号。\n' +
  '3. **绝不出现**任何真实歌手/艺人/组合姓名、品牌名；**绝不引用**他人已发表歌词的成句。\n' +
  '4. 主题只按给到的听感与场景写；内容健康，不涉政、不涉黄、不教唆自伤。\n' +
  '5. 按目标时长控制篇幅：大约每 30 秒 8–14 字一行，宁短勿长。';

const MAX_CHARS = 4000;      // 载荷上限：引擎吃的歌词不该是长文
const MAX_LINES = 80;
const MIN_LINES = 4;         // 短于这个就不算一首歌，宁可不填

// 段落标记闸门（机械校验，不信任提示词工程 —— 与 replica closeToCatalog 同一纪律）：
// 没有 [Verse]/[Chorus] 的文本进了引擎就是一坨被当歌词硬唱的字，用户听得出。
const SECTION_RE = /^\s*\[(Verse|Chorus|Bridge|Intro|Outro|Hook)\]/im;

function clean(text) {
  if (!text) return '';
  let s = String(text).replace(/\r\n?/g, '\n').trim();
  s = s.replace(/^```(?:json|text)?\s*/i, '').replace(/```\s*$/, '').trim();
  const lines = s.split('\n').map((l) => l.trim()).filter(Boolean).slice(0, MAX_LINES);
  // 模型偶尔在词前加一句"好的，"或"歌名：xxx"——那是话不是词，逐行剔掉
  const skip = /^(好的|以下是|这是|当然|歌名|标题|注|说明|简介)[:：]/;
  const body = lines.filter((l) => !skip.test(l));
  return body.join('\n').trim().slice(0, MAX_CHARS);
}

// 真出词 = 过闸门：有段落标记 + 行数够 + 去掉标记后还有字。任何一条不过都算没写成。
function gate(raw) {
  const lyrics = clean(raw);
  if (!lyrics) return null;
  if (!SECTION_RE.test(lyrics)) return null;
  const contentLines = lyrics.split('\n')
    .map((l) => l.trim())
    .filter((l) => l && !/^\[[^\]]*\]$/.test(l));   // 只数正文，段落标记不算行
  if (contentLines.length < MIN_LINES) return null;
  return lyrics;
}

// 主题素材：主题句 + 情绪/曲风/质感词 + BPM/时长 + 来源（复刻谱摘要走 prompt 传进来，
// 本模块不认识复刻，也不许认识 —— 词表与合规闸门在调用侧已经收过一遍）。
function userText(f) {
  const bits = [];
  bits.push('主题/场景：' + (String(f.prompt || '').trim() || '（未指定，按下面的曲风与情绪自由写）'));
  if (f.mood) bits.push('情绪：' + f.mood);
  if (Array.isArray(f.tags) && f.tags.length) bits.push('曲风与质感：' + f.tags.slice(0, 12).join('、'));
  if (f.voice) bits.push('人声：' + f.voice);
  if (f.bpm) bits.push('速度约 ' + f.bpm + ' BPM');
  if (f.sec) bits.push('目标时长约 ' + Math.round(f.sec) + ' 秒');
  bits.push('请用中文写，输出 JSON。');
  return bits.join('\n');
}

/**
 * 写一首词的歌词。**任何失败都返回 null**（调用方把歌词留空，执行器如实降级为纯音乐）。
 * @param {{prompt?:string,mood?:string,tags?:string[],voice?:string,bpm?:number,sec?:number}} f
 * @param {{timeoutMs?:number,log?:Function}} [opts]
 * @returns {Promise<{title:string,lyrics:string}|null>}
 */
// 失败原因要在审计里读得懂：真机 2026-11-30 首版把 AbortError 记成了一串 "20"
// （DOMException.ABORT_ERR 的数字码），看的人根本不知道是"等死了"还是"没连上"，多排了两轮。
function unavailableReason(e, tmo) {
  if (e && (e.name === 'AbortError' || e.code === 20 || e.code === 'ABORT_ERR')) return 'aborted@' + tmo + 'ms';
  return String((e && (e.message || e.code)) || e).slice(0, 80);
}

async function writeLyrics(f, opts) {
  const o = opts || {};
  // 超时**不许自己拍脑袋**：8090 上是思考模型（答案整体落在 reasoning，还要给推理留 token）。
  // 踩坑记录（同一族，三次）：
  //  · 2026-11-23 仓库把单轮 LLM 从 20s 上调到 60s（config.llmTimeoutMs）；
  //  · 2026-11-30 本模块首版写死 30s → 真机 K90 稳定 `detail='20'`（ABORT_ERR），假引擎测不出来；
  //  · 2026-12-01 小米13（98fc9410）对齐到 60s 之后**仍然**被真机打回 `aborted@60000ms`：
  //    共享 vLLM 上同一时刻还跑着 replica 分析（同一天它自己也撞了 90s 天花板，见 prompts/replica.js:72
  //    那条"60s 贴脸超时"的实测教训）。空闲时一轮词 13~18s，排队时 60s 就是贴脸。
  // 所以取 max(仓库值, 120s)：这是**写一整首能唱的词**，不是分类；宁可多等，不许白做。
  // 判词 V41-⑦ 把这个数值钉住（低于 120s 直接红）。
  const tmo = o.timeoutMs || Math.max(config.llmTimeoutMs || 60000, 120000);
  // 便宜那一档（无思考）给的预算：实测中位 5.2s，但闸排队的时间也算在这一档里，留富余
  const cheapTmo = o.cheapTimeoutMs || Math.max((config.llmCheapTimeoutMs || 15000) + 10000, 25000);
  const messages = [{ role: 'system', content: SYSTEM }, { role: 'user', content: userText(f || {}) }];
  // **两档兜底**：先让思考模型好好写（质量优先），它等死了 / 上游炸了 / 队都排不上 / 吐的是废词，
  // 就用「不思考」那一档再要一次（2026-12-02 实测中位 5.2s，抽检照样含 [Verse]/[Chorus]）。
  // 为什么值得再要这一趟：2026-12-01 小米13 真机上思考档被共享 vLLM 排队撞死在超时上，用户拿到的是
  // 空词 + 一首没人唱的歌，而界面那句承诺是「不填就由 AI 按这份风格画像自动写词」——
  // **宁要一版 5 秒出来的能唱的词，不要一次体面的降级。**（审计用 fast 字段把两档分开，不许混报）
  const tiers = [{ thinking: true, tmo }, { thinking: false, tmo: cheapTmo }];
  let out = null;
  let why = 'unavailable';
  let detail = null;
  for (const tier of tiers) {
    const tag = tier.thinking ? '' : '@cheap';
    let raw;
    try {
      raw = await P.chatCompletion(messages, tier.tmo, { kind: 'lyricist', thinking: tier.thinking });
    } catch (e) {
      // 审计里要能一眼看出"是等死了还是根本没连上"——写成一串数字害我排了两轮真机
      why = 'unavailable'; detail = unavailableReason(e, tier.tmo) + tag;
      continue;
    }
    let lyrics = null;
    let title = '';
    const parsed = P.extractJson(raw);
    if (parsed && typeof parsed === 'object') {
      lyrics = gate(parsed.lyrics);
      title = String(parsed.title || '').trim().slice(0, 40);
    }
    if (!lyrics) lyrics = gate(raw);     // 模型直接吐裸文本也给一次机会
    if (!lyrics) { why = 'malformed'; detail = 'no usable lyrics' + tag; continue; }
    // 机器写的词也要过人的词库：命中就地作废（不许把整次出歌打成 400，那是用户没犯的错）
    try {
      rules.moderateFields([lyrics, title]);
    } catch (e) {
      why = 'moderation_block'; detail = 'hit lexicon' + tag; continue;
    }
    out = { title, lyrics, fast: tier.thinking === false };
    break;
  }
  if (!out) {
    if (o.log) o.log(why, detail);
    return null;                       // 两档都拿不到词：诚实退让，让执行器那条 v40 护栏兜底
  }
  return out;
}

module.exports = {
  writeLyrics,
  // defaultTimeoutMs 暴露出来是给 V41-⑦ 钉的：本模块的等待时长必须跟着"思考模型"那条
  // 已经踩过坑的数走（config.llmTimeoutMs），不许再退回拍脑袋的 30s。
  _test: { gate, clean, userText, SECTION_RE, unavailableReason, defaultTimeoutMs: () => Math.max(config.llmTimeoutMs || 60000, 120000) },
};
