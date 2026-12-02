// IntentCard 编译：system prompt + OpenAI 兼容客户端（20s 超时重试 1 次）+ 词典确定性兜底（2026-11-23）
'use strict';
const config = require('../config');
const U = require('../core/util');
const M = require('../core/modelnodes');
const dict = require('./dictionary');
const store = require('../core/store');   // 只为 `llm.call` 审计：慢在哪一档，得有数

const SYSTEM_PROMPT = [
  '你是音乐创作意图编译器。根据用户的语音转写或图像场景描述，产出一张 IntentCard。',
  '只输出一个严格 JSON 对象，不要任何解释、不要 markdown 代码块。字段：',
  '{"mood":["情绪词1","情绪词2"],"scene_desc":"一句话场景描述","genre_hypotheses":["风格1","风格2"],',
  '"vocal":"song|instrumental|unknown","duration_hint":"如 45s/1分钟/未知",',
  '"confidence":0到1的小数,"bpm":整数或null,"tags":["英文标签"],',
  '"questions":[{"q_idx":0,"q":"澄清问题","options":[{"idx":0,"label":"选项","set":{"tags_add":["英文标签"],"genre_add":["风格"],"mood_add":["情绪"],"vocal":"song|instrumental","bpm":整数,"sec":整数,"dim":"维度名"}}],"recommended_idx":0}]}',
  // v5.5.9：选项必须自带 set。不教它带 set，回填就只能回头猜标签字面，那是「勾女声出男声」的起点。
  '规则：每个选项尽量带 set（它决定用户选完后**具体改哪些参数**）；标签用英文，vocal 只能是 song 或 instrumental；拿不准就不带 set，不要瞎填。',
  '规则：每题 options 为 2-4 个且必须给出 recommended_idx（推荐项可为任意下标，不限前两项）；',
  '信息足够（confidence>=0.75）时 questions 必须为空数组；信息不足时把 confidence 降到 0.75 以下并给澄清题。',
  'mood 用中文常用情绪词；不确定填 unknown，禁止编造。',
].join('\n');

// ——————————————————————————————————————————————————————————————————————————
// 智能体（伴创）这一侧的**输出规矩**（2026-11-29 小米13 `98fc9410` 真机之后加的这一条）
//
// 现场：同一个位置连着两轮各编一个时长 ——
//   第一轮「已经开始排队了，这次会出 3 条候选（约 3 分钟一首）」
//   第二轮「已经开始排队了，这次会出 3 条候选（约 45 秒一条）」
// 这两个数**服务端从来没有给过它**：`/v1/agent/*` 全程没有一个 ETA 字段（`PROPOSAL_TOOLS` 的
// `est.minutes` 只进确认票给界面看，不进模型可见的任何载荷），所以那是凭空造的数，
// 而且自己打自己的脸。这与我们已经砍掉的"呼吸转圈里的假预计时长"是同一类东西。
//
// 三条口径，与今天定过的"只说实话"一致：
//  ① **修源头，不修嘴**：这里只在它开口之前把规矩说清；绝不拿判据去删/改模型已经回的话
//     （那条路今天已经被否掉一次 —— `agentLooksLikeSelfIntro` 那个过滤器已删）。
//  ② 拿不准就直说拿不准，不许填一个数糊过去。
//  ③ 规矩挂在**服务端**：老包不重装也能被兜住（与 `thinking` 默认反转同一理由）。
//     挂载点在 `api/agent.js` 的 `withOutputRules()`（`/v1/agent/llm` 转发前）。
// 一个字不提钱（v5.9.8 红线，`scripts/verify_agent_ui.mjs` 扫 api/agent.js 的字面量）。
const AGENT_RULE_MARK = '【服务端规矩';
const AGENT_OUTPUT_RULES = [
  AGENT_RULE_MARK + ' · 只说实话】',
  '1. 只说你这一轮真拿到的东西：工具的返回、任务单上的参数、上面这些消息里已有的字。',
  '2. 不许承诺任何时长、快慢、进度百分比 —— 「约 3 分钟一首」「大概 45 秒一条」「还要 5 分钟」'
    + '「已经推进到 60%」这一类，只要不是从你看到的读数里抄来的，就是编数，一个字都不许说。',
  '3. 分清两种数：任务单上写的「大约 180 秒」是**这首歌要多长**（那是参数，可以说）；'
    + '「后台还要多久出结果」是预估，服务端没给你读数，你就没有依据。',
  '4. 拿不准就直说拿不准：讲「这个我这边没有依据，得等后台回了才算数」，别填一个数糊过去。',
  '5. 没办完别说办完；后台回了失败就说失败，并把它回的原话（例如那个错误码）念给用户。',
  '6. 编号、作品、条目一律用工具回给你的那一个，不许自己编。',
].join('\n');

// 「无来源时长」判据 —— **只给判词与机检用，不许接进生产链路去删模型的话**。
// 为什么要有它：这条缺陷（缺陷 B）要能被测试抓住，而"抓"的落点只能是产出文本；
// 但抓到了也不许在端侧/服务端动文案（那是审查服务器回话，今天已被否掉一次）。
// 判据刻意做成**语境式**：单独的「大约 180 秒」（那是歌曲时长，是参数，来自任务单）不算，
// 只有绑上"还要多久 / 一首 / 一条 / 排队 / 就出"这类**交付时长**语境才算 —— 免得把正当参数咬掉。
const DURATION_CLAIMS = [
  { re: /(约|大约|大概|预计|估计|差不多)\s*[（(]?\s*\d+(\.\d+)?\s*(分钟|分|秒钟|秒|小时)[^。！？\n]{0,8}?(一首|一条|一镜|一个|就出|就好|出好|内出|之内|以内|等待|排队|交付|完成|出结果)/g, why: '给交付时长编了个数' },
  { re: /(还要|再等|再过|不出意外|用不了)[^。！？\n]{0,8}?\d+(\.\d+)?\s*(分钟|秒钟|秒|小时)/g, why: '承诺了还要多久' },
  { re: /\d+(\.\d+)?\s*(分钟|秒钟|秒|小时)\s*(左右|上下)/g, why: '交付时长报了个"左右"' },
  { re: /(进度|完成度|推进)[^。！？\n]{0,6}?\d+\s*%|(\d+)\s*%\s*(的)?(进度|完成度|完成)/g, why: '报了没有依据的进度百分比' },
  { re: /(马上|一会儿|很快|稍等|片刻)[^。！？\n]{0,4}(就好|就出|就出来|出好|完成)/g, why: '没有依据的"马上"类承诺' },
];

// 挑出产出里"没有来源的时长 / 进度"承诺。返回 [{text, why}]，空数组 = 干净。
function unsourcedDurationClaims(text) {
  const s = String(text == null ? '' : text);
  const hits = [];
  for (const { re, why } of DURATION_CLAIMS) {
    re.lastIndex = 0;
    let m;
    while ((m = re.exec(s)) !== null) {
      hits.push({ text: m[0], why });
      if (m.index === re.lastIndex) re.lastIndex++; // 零宽匹配防死循环
    }
  }
  return hits;
}

// 把上面的规矩挂进这一轮转给上游的消息里（`api/agent.js` 在 `/v1/agent/llm` 转发前调它）。
//
// 三条讲究：
//  · **幂等**：同一次会话重放、或端侧已经把规矩带在身上（内容里有 [AGENT_RULE_MARK]）就不重复挂 ——
//    同一条规矩念两遍正是"念两遍"那一族；
//  · **位置对**：端侧送来的第一条就是 system（`agent_guardrails.composeSystem`），
//    规矩并进它那一条里，条数不变、位置也还是模型最先读到的地方；端侧没送才新起一条；
//  · 这里只**加**不**删**：模型已经回的话一个字都不动（见上面「修源头，不修嘴」）。
function withOutputRules(messages) {
  const list = Array.isArray(messages) ? messages : [];
  const head = list.length ? list[0] : null;
  if (head && String(head.role || '') === 'system') {
    const c = String(head.content == null ? '' : head.content);
    if (c.includes(AGENT_RULE_MARK)) return list;
    return [{ ...head, content: (c ? c + '\n\n' : '') + AGENT_OUTPUT_RULES }, ...list.slice(1)];
  }
  return [{ role: 'system', content: AGENT_OUTPUT_RULES }, ...list];
}

// —— OpenAI 兼容单端点调用（DGX 托管多模态，文本+图像同一 /chat/completions）——
// 端点/模型名走运行时节点解析（后台可配，不写死）；空表或节点失效时回退 config 默认值。
//
// 这是**全仓唯一出口**（MV 助手 / L2 编译 / 审片 / 意图卡 / 写词 / 风格归纳 14 个调用点都从这儿出去），
// 所以「共享 vLLM 慢」这一族只有这一处治得动。2026-12-02 实测（tmp/llm_thinking_probe.py，同一 prompt、
// 思考开/关各跑 3 次，机器空闲时段）：
//   封闭词表映射：思考开 中位 6.8s（reasoning 中位 471 字）→ 思考关 中位 2.7s（reasoning 归零），抽检都合格
//   写一整首词：  思考开 中位 16.5s（reasoning 中位 748 字）→ 思考关 中位 5.2s，抽检两档都含 [Verse]/[Chorus]
//   并发 4 路一起打进去墙钟 13s —— **瓶颈不是吞吐，是每条请求自己要吐多少思考 token、以及在别人后面排多久**
//   （真机 2026-12-01 小米13：同一入口排队时把 60s 天花板直接撞死，见契约 v5.11.8）
// 出口因此管三件事，谁都不许绕过去自己拍脑袋：
//   ① 任务自己声明要不要思考：封闭词表映射关掉（2~3 倍），创作类留着（质量优先）；
//   ② 并发闸 + 排队上限：挤爆时**快失败**让上层立刻走兜底，而不是把用户钉在界面上等满 120s
//      再给他一个"理解服务没走通"的降级结果 —— 宁快失败，不慢降级；
//   ③ 每次调用落 `llm.call` 审计（耗时/排队时长/思考档/是否重试/为什么失败）：以后调超时看数，
//      不再靠真机碰运气（这一族已经付过三次学费：20s→60s、30s→60s、60s→120s）。
const LLM_QUEUE_FULL = 'LLM_QUEUE_FULL';
let llmInflight = 0;
const llmWaiters = [];

// 闸的参数**调用时**读，不是启动时快照：判词与运维都能在运行中改（config 是普通对象）。
function llmMaxConcurrent() {
  const n = Number(config.llmMaxConcurrent);
  return Number.isFinite(n) && n > 0 ? n : Infinity;   // 0/负数 = 不限路数（保留加闸之前的行为）
}
function llmQueueWaitMs() {
  const n = Number(config.llmQueueWaitMs);
  return Number.isFinite(n) && n >= 0 ? n : 20000;
}

// 拿到一个槽 = 返回**排队等了多久**（ms）。排不上就带 LLM_QUEUE_FULL 快失败，绝不无限等。
function acquireSlot() {
  if (llmInflight < llmMaxConcurrent()) { llmInflight++; return Promise.resolve(0); }
  return new Promise((resolve, reject) => {
    const w = { resolve, reject, t0: Date.now(), timer: null };
    w.timer = setTimeout(() => {
      const i = llmWaiters.indexOf(w);
      if (i < 0) return;                       // 刚好在这一刻被放行，别重复处理
      llmWaiters.splice(i, 1);
      const e = new Error('理解服务排队超过 ' + llmQueueWaitMs() + 'ms 未轮到（'
        + (llmInflight + llmWaiters.length) + ' 路在抢同一个理解服务）');
      e.code = LLM_QUEUE_FULL;
      reject(e);
    }, llmQueueWaitMs());
    llmWaiters.push(w);
  });
}
function releaseSlot() {
  llmInflight--;
  const w = llmWaiters.shift();                // 超时走掉的那些已经在自己的 timer 里摘干净
  if (w) { clearTimeout(w.timer); llmInflight++; w.resolve(Date.now() - w.t0); }
}

// 请求体单独抽出来：这是"思考到底关没关"唯一的物证，判词 V42-① 直接盯它，不走网络。
function buildBody(node, messages, o) {
  const opts = o || {};
  const thinking = opts.thinking !== false;              // 默认开：既有 14 个调用点行为一字不变
  const maxTokens = Number(opts.maxTokens) || (thinking ? 3000 : 1200);
  const body = {
    model: node.engine || config.llmVlmModel,
    messages,
    temperature: opts.temperature == null ? 0.3 : opts.temperature,
    // 思考模型（qwen38-fp4）答案可能整体落在 reasoning，max_tokens 须给推理留量；无思考时 1200 足够
    max_tokens: maxTokens,
    stream: false,
  };
  // 本文件 chatToolCall 那条注释里的实测结论：vLLM 上只有 chat_template_kwargs.enable_thinking
  // 真能把 reasoning 归零 —— 只把 temperature 调低、或在 prompt 里写"别想"都不算关。
  if (!thinking) body.chat_template_kwargs = { enable_thinking: false };
  return body;
}

async function chatCompletion(messages, timeoutMs, opts) {
  const o = opts || {};
  const node = M.resolveNode('llm') || { endpoint: config.llmVlmUrl, engine: config.llmVlmModel };
  const url = String(node.endpoint).replace(/\/$/, '') + '/chat/completions';
  const thinking = o.thinking !== false;
  // 无思考那一档不必给思考的预算：实测中位 2~5s，再等就是排队，而排队该由闸来说话
  const tmo = timeoutMs || (thinking ? config.llmTimeoutMs : (config.llmCheapTimeoutMs || 15000));
  const body = buildBody(node, messages, o);
  const t0 = Date.now();
  let queueMs = 0, got = false, ok = false, why = null;
  try {
    queueMs = await acquireSlot();
    got = true;
    const ctrl = new AbortController();
    const timer = setTimeout(() => ctrl.abort(), tmo);
    try {
      const res = await fetch(url, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify(body),
        signal: ctrl.signal,
      });
      if (!res.ok) throw new U.ApiError('INTERNAL', '后台理解服务不可用(' + res.status + ')');
      const data = await res.json();
      const msg = data && data.choices && data.choices[0] && data.choices[0].message;
      const text = msg && (msg.content || msg.reasoning); // 2026-11-23 实测：thinking 输出在 reasoning 字段
      if (!text) throw new U.ApiError('INTERNAL', '后台理解服务返回为空');
      ok = true;
      return String(text);
    } finally {
      clearTimeout(timer);
    }
  } catch (e) {
    why = String((e && (e.code || e.name)) || (e && e.message) || e).slice(0, 80);
    throw e;
  } finally {
    if (got) releaseSlot();
    if (o.log !== false) {
      try {
        store.log('llm.call', {
          kind: o.kind || 'anon', thinking: thinking ? 1 : 0,
          ms: Date.now() - t0 - queueMs, queue_ms: queueMs,
          max_tokens: body.max_tokens, ok: ok ? 1 : 0, why,
          retried: o.retryNo ? 1 : 0, node: node.id || null,
        });
      } catch (e) { /* 审计不许把业务带崩 */ }
    }
  }
}
async function chatCompletionWithRetry(messages, timeoutMs, opts) {
  const o = opts || {};
  const tries = Math.max(0, Number(config.llmRetries) || 0) + 1;
  let last;
  for (let i = 0; i < tries; i++) {
    try { return await chatCompletion(messages, timeoutMs, Object.assign({}, o, { retryNo: i })); }
    catch (e) {
      last = e;
      // 连队都排不上，就别再排第二次：快失败正是它的目的，重试只会把用户钉得更久
      if (e && e.code === LLM_QUEUE_FULL) break;
      if (i < tries - 1) await new Promise((r) => setTimeout(r, 800)); // 退避：给刚腾空的那一格一点时间
    }
  }
  throw last;
}

// —— 原生 function calling（契约 v5.5；探针实测 qwen38-fp4 原生支持 tools/tool_calls）——
// 与 chatCompletion 的关键差异，也是本次要替掉手搓 JSON 协议的原因：
//   思考模型决定调用工具时 **content 为 null、推理整体落在 reasoning**（附录 A 实测）。
//   所以这里**绝不**复用 `msg.content || msg.reasoning` 那套兜底 —— 那会把"它正在琢磨调哪个工具"
//   的推理过程当成回复吐给用户。事实照实返回，取舍策略留给调用方。
// 返回 null = 该端点不认 tools（老版本 vLLM 会 4xx 拒绝带 tools 的请求）。这是能力缺失不是故障，
// 如实报 null 让上层回落文本协议，不能把整条助手链路打成 500。

// 上游节点解析与 URL 拼装（非流式与流式**共用一份**：两条路各写一遍必然漂移，
// 而漂移的代价是"流式那半边偷偷改了思考开关/超时"这类查半天的事故）。
function llmTarget() {
  const node = M.resolveNode('llm') || { endpoint: config.llmVlmUrl, engine: config.llmVlmModel };
  return {
    url: String(node.endpoint).replace(/\/$/, '') + '/chat/completions',
    engine: node.engine || config.llmVlmModel,
  };
}

// 思考开关（2026-11-28 **反转默认**，DB 铁证 + 真机实测）：
//   `agent_usage` 里连排 `completion_tokens 1024 / reasoning_tokens 1024` —— 思考把整份 max_tokens
//   预算吃光，**正文是空的**（今天实测：300 token 时 reasoning 468 字、content 0 字），端侧只能顶出
//   「这次我没能给出可用的答复」；而开思考单发 47–48 秒，就是老板说的「跟卡死了一样」。
//   原来这里写的是「只在客户端显式 thinking:false 时下发」，理由是不改变老客户端行为 ——
//   判断错了：**默认行为本身就是坏的**（vLLM 默认开思考），老包（老板手上那个就是不传 thinking 的包）
//   活该被服务端兜住。所以语义定为：**缺省 = 关思考**，只有显式 `thinking:true` 才开。
//   vLLM 上只有 chat_template_kwargs.enable_thinking 真能关掉思考（reasoning 归零）；
//   `thinking_enabled:false`、`thinking_budget:0` 两种写法都压不住 —— 实测照出 reasoning，别再试。
function thinkingOn(opts) { return !!(opts && opts.thinking === true); }

// 上游请求体（非流式/流式同一份）。
function upstreamBody(model, messages, opts, tools, stream) {
  const body = {
    model, messages, temperature: 0.2,
    // max_tokens 要给推理留量：thinking 模型的 reasoning 与 content 共享这个预算，
    // 给小了会在推理中途被截，表现为"永远不出 tool_calls"而非报错，极难归因。
    max_tokens: opts.maxTokens || 1500,
    stream: !!stream,
    ...(thinkingOn(opts) ? {} : { chat_template_kwargs: { enable_thinking: false } }),
    // **没有工具就不要带 tools/tool_choice**。vLLM 对 `tools: []` + `tool_choice:"auto"`
    // 直接 400（实测报文：`tools` must not be an empty array），而我方把这种 400 翻译成
    // 「当前模型不支持工具调用」并回 503 —— 于是"这一轮本来就不需要工具"的纯聊天回合被整轮误杀
    // （真机 K90 2026-11-28 实测：同一模型带 tools 时 tool_calls 正常返回，模型没问题，
    //  是我们的请求形状有问题）。
    ...(Array.isArray(tools) && tools.length
      ? { tools, tool_choice: 'auto', parallel_tool_calls: false }
      : {}),
  };
  // 流式下唯一能拿到 token 读数的办法：让上游在收尾补一枚只带 usage 的块。
  // 没有它，流式这一路就**记不上账**（agent_usage 会是 0/0，成本闸门读到的是假安静）。
  if (stream) body.stream_options = { include_usage: true };
  return body;
}

// 上游 4xx/5xx 的**如实**转述：以前一律压成「后台理解服务不可用(400)」，端侧再演一轮空正文，
// 用户看到的是客套话而不是故障。这里把上游给的原因带回去（过一遍黑话清洗 + 限长，别把 JSON 甩脸上）。
function upstreamErrorMessage(status, rawBody) {
  let detail = '';
  try {
    const j = JSON.parse(String(rawBody || ''));
    detail = (j && j.error && j.error.message) || (j && j.message) || '';
  } catch (e) {
    detail = String(rawBody || '');
  }
  detail = String(detail).replace(/\s+/g, ' ').trim().slice(0, 120);
  return U.sanitizeEngineNames('理解服务这轮没答上来（HTTP ' + status + (detail ? '：' + detail : '') + '）');
}

function toToolCalls(calls) {
  const list = Array.isArray(calls) ? calls : [];
  // arguments 是**未校验的模型输出**，保持原始字符串交给调用方 parse + 收敛，这里不做任何信任
  return list.map((c) => ({
    id: (c && c.id) || null,
    name: String((c && c.function && c.function.name) || ''),
    arguments: String((c && c.function && c.function.arguments) || ''),
  })).filter((c) => c.name);
}

async function chatToolCall(messages, tools, opts) {
  opts = opts || {};
  const { url, engine } = llmTarget();
  const tmo = opts.timeoutMs || config.llmTimeoutMs;
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), tmo);
  try {
    const res = await fetch(url, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify(upstreamBody(engine, messages, opts, tools, false)),
      signal: ctrl.signal,
    });
    if (!res.ok) {
      const body = await res.text().catch(() => '');
      if ((res.status === 400 || res.status === 422) && /\btools?\b|tool_choice|function/i.test(body)) return null;
      throw new U.ApiError('BAD_GATEWAY', upstreamErrorMessage(res.status, body), 502);
    }
    const data = await res.json();
    const ch = (data && data.choices && data.choices[0]) || null;
    const msg = (ch && ch.message) || {};
    return {
      content: msg.content == null ? null : String(msg.content),
      reasoning: msg.reasoning == null ? null : String(msg.reasoning ?? msg.reasoning_content),
      toolCalls: toToolCalls(msg.tool_calls),
      finishReason: (ch && ch.finish_reason) || null,
      usage: (data && data.usage) || null,
    };
  } finally {
    clearTimeout(timer);
  }
}

// ——————————————————————————————————————————————————————————————————————————
// 真流式（2026-11-28）：把上游的 SSE 增量**边收边转发**给调用方，不等整段生成完。
//
// 与 chatToolCall 的差别只有一处形状：上游请求带 `stream:true` + `stream_options.include_usage`，
// 其余（思考开关、tools 省略、超时分级、400 判"不支持工具"）共用同一份 upstreamBody，
// 免得两条路各自漂移。**返回体与 chatToolCall 逐字同形**，调用方可以在两条路之间自由切换。
//
// tool_calls 在流式下怎么保证不丢：vLLM 把一次调用切成若干 `delta.tool_calls` 分片，
// 首片带 id+function.name，后续片只带 function.arguments 的续写。这里按 `index` 归并
// （`_accumToolCall`），**收完整个流**才交出去 —— 正文是增量、工具调用是整份，
// 二者互不牵连：正文没流完不影响工具，工具没拼完也不会被当成"这一轮没有工具"。
// ——————————————————————————————————————————————————————————————————————————
async function chatToolCallStream(messages, tools, opts, onDelta) {
  opts = opts || {};
  const { url, engine } = llmTarget();
  const tmo = opts.timeoutMs || config.llmTimeoutMs;
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), tmo);
  // 客户端断开 → 别继续替上游烧 token
  if (opts.signal) {
    if (opts.signal.aborted) ctrl.abort();
    else opts.signal.addEventListener('abort', () => ctrl.abort(), { once: true });
  }
  try {
    const res = await fetch(url, {
      method: 'POST',
      headers: { 'content-type': 'application/json', accept: 'text/event-stream' },
      body: JSON.stringify(upstreamBody(engine, messages, opts, tools, true)),
      signal: ctrl.signal,
    });
    if (!res.ok) {
      const body = await res.text().catch(() => '');
      if ((res.status === 400 || res.status === 422) && /\btools?\b|tool_choice|function/i.test(body)) return null;
      throw new U.ApiError('BAD_GATEWAY', upstreamErrorMessage(res.status, body), 502);
    }
    if (!res.body) throw new U.ApiError('BAD_GATEWAY', '理解服务没把这轮的话送回来（连接没有数据）', 502);

    const acc = { content: '', reasoning: '', finishReason: null, usage: null, chunks: 0, sawDone: false };
    const calls = new Map(); // index → {id,name,arguments}，按 index 归并分片
    let buf = '';
    const decoder = new TextDecoder();
    const handle = (line) => {
      const s = line.trim();
      if (!s.startsWith('data:')) return;      // SSE 注释/心跳/`event:` 行一律忽略
      const payload = s.slice(5).trim();
      if (!payload) return;
      if (payload === '[DONE]') { acc.sawDone = true; return; }
      let j;
      try { j = JSON.parse(payload); } catch (e) { return; } // 单行坏帧不该掀翻整轮
      acc.chunks++;
      if (j.usage) acc.usage = j.usage;                       // 收尾那枚只带 usage 的块
      const ch = Array.isArray(j.choices) && j.choices[0];
      if (!ch) return;
      if (ch.finish_reason) acc.finishReason = ch.finish_reason;
      const d = ch.delta || {};
      if (typeof d.content === 'string' && d.content) {
        acc.content += d.content;
        if (typeof onDelta === 'function') onDelta(d.content); // 边收边转发，不等整段
      }
      // 思考留痕：只累计**不上屏**（方案附录 A 的陷阱 —— reasoning 永远不是回复）
      const r = d.reasoning != null ? d.reasoning : d.reasoning_content;
      if (typeof r === 'string' && r) acc.reasoning += r;
      if (Array.isArray(d.tool_calls)) {
        for (const c of d.tool_calls) {
          if (!c || typeof c !== 'object') continue;
          const idx = Number.isFinite(Number(c.index)) ? Number(c.index) : calls.size;
          const cur = calls.get(idx) || { id: null, name: '', arguments: '' };
          if (c.id) cur.id = String(c.id);
          const fn = c.function || {};
          if (typeof fn.name === 'string' && fn.name) cur.name += fn.name;
          if (typeof fn.arguments === 'string') cur.arguments += fn.arguments;
          calls.set(idx, cur);
        }
      }
    };
    for await (const chunk of res.body) {
      buf += decoder.decode(chunk, { stream: true });
      let nl;
      while ((nl = buf.indexOf('\n')) !== -1) { handle(buf.slice(0, nl)); buf = buf.slice(nl + 1); }
    }
    buf += decoder.decode();
    if (buf) handle(buf);

    const toolCalls = Array.from(calls.values()).filter((c) => c.name).map((c) => ({
      id: c.id, name: c.name, arguments: c.arguments,
    }));
    // 上游一个 `data:` 帧都没给 → 这不是"模型没话说"，是这轮根本没跑起来，如实报错。
    if (!acc.chunks && !acc.sawDone) {
      throw new U.ApiError('BAD_GATEWAY', '理解服务这轮一个字都没吐出来，再让我说一次就行。', 502);
    }
    return {
      content: acc.content ? acc.content : null,
      reasoning: acc.reasoning ? acc.reasoning : null,
      toolCalls,
      finishReason: acc.finishReason,
      usage: acc.usage,
    };
  } finally {
    clearTimeout(timer);
  }
}

// 宽松 JSON 提取（模型可能包 ```json 或前后带话）
function extractJson(text) {
  const s = String(text || '');
  const fenced = /```(?:json)?\s*([\s\S]+?)```/i.exec(s);
  const body = fenced ? fenced[1] : s;
  const start = body.indexOf('{');
  const end = body.lastIndexOf('}');
  if (start === -1 || end <= start) return null;
  return U.jparse(body.slice(start, end + 1), null);
}

// 归一化 LLM 输出为契约 intent 字段
// v5.5.9：`set` 是**模型产出的不可信输入**，在投递层就收干：只认白名单键、数组限长、数值限域。
// 写入侧 api/intent.js:applyOptionToCard 还有一道同样口径的校验 —— 纵深防御，两处都得有，
// 少一处就意味着模型能用一个越界 bpm 或一万个 tag 直接落进 gen_params。
function sanitizeOptionSet(v) {
  if (!v || typeof v !== 'object' || Array.isArray(v)) return null;
  const out = {};
  const arr = (k, max, len) => {
    if (!Array.isArray(v[k])) return;
    const a = v[k].map((t) => String(t == null ? '' : t).trim().slice(0, len)).filter(Boolean).slice(0, max);
    if (a.length) out[k] = a;
  };
  arr('tags_add', 5, 24);
  arr('genre_add', 3, 24);
  arr('mood_add', 3, 20);
  if (typeof v.vocal === 'string' && ['song', 'instrumental', 'unknown'].includes(v.vocal)) out.vocal = v.vocal;
  if (Number.isFinite(Number(v.bpm))) { const b = Math.round(Number(v.bpm)); if (b >= 40 && b <= 200) out.bpm = b; }
  if (Number.isFinite(Number(v.sec))) { const s = Math.round(Number(v.sec)); if (s >= 15 && s <= 240) out.sec = s; }
  if (typeof v.dim === 'string' && v.dim.trim()) out.dim = v.dim.trim().slice(0, 24);
  return Object.keys(out).length ? out : null;
}

function normalizeCard(raw, opts) {
  opts = opts || {};
  const card = {
    mood: U.toArr(raw && raw.mood).slice(0, 3),
    scene_desc: String((raw && raw.scene_desc) || '').slice(0, 300),
    genre_hypotheses: U.toArr(raw && raw.genre_hypotheses).slice(0, 3),
    vocal: ['song', 'instrumental'].includes(raw && raw.vocal) ? raw.vocal : 'unknown',
    duration_hint: String((raw && raw.duration_hint) || '').slice(0, 40),
    confidence: U.clamp(raw && raw.confidence, 0, 1),
    bpm: raw && Number.isFinite(Number(raw.bpm)) && Number(raw.bpm) > 0 ? Math.round(Number(raw.bpm)) : null,
    tags: U.toArr(raw && raw.tags).slice(0, 6),
    questions: [],
  };
  const qs = Array.isArray(raw && raw.questions) ? raw.questions : [];
  // v5.5.8：题量按卡分档（伴创 3，其余默认 2），不再全局钳 2。
  const cap = Number.isFinite(opts.askBudget) && opts.askBudget >= 1 && opts.askBudget <= 3 ? Math.trunc(opts.askBudget) : 2;
  card.questions = qs.slice(0, cap).map((q, i) => ({
    q_idx: i,
    q: String((q && q.q) || '').slice(0, 120),
    // v5.5.9：options 必须**带着 set 过这一关**。此前只留 {idx,label}，把 set 剥得一干二净，
    // 于是回填只能回头猜标签字面 —— 那正是「勾女声出男声」的起点。
    options: (Array.isArray(q && q.options) ? q.options : []).slice(0, 4).map((o, idx) => {
      const src = o && typeof o === 'object' ? o : {};
      const out = { idx, label: String(typeof o === 'string' ? o : (src.label) || '').slice(0, 60) };
      const st = sanitizeOptionSet(src.set);
      if (st) out.set = st;
      return out;
    }).filter(o => o.label),
    // 原实现 Math.min(recommended_idx, 1) 把推荐位**永久钳死在 0/1**：4 选项题里正确项排在 2/3
    // 时永远拿不到高亮。这里按实际选项数钳（下面重编号处再钳一次，两处一致）。
    recommended_idx: Math.max(0, Math.trunc(Number((q && q.recommended_idx) || 0))),
  })).filter(q => q.q && q.options.length >= 2);
  // 重编号 q_idx 连续
  card.questions.forEach((q, i) => { q.q_idx = i; q.options.forEach((o, j) => { o.idx = j; }); q.recommended_idx = U.clamp(q.recommended_idx, 0, Math.max(0, q.options.length - 1)); });
  return card;
}

// 服务端强制澄清纪律：轮次≤2、每题必带 recommended_idx、options 2-4、confidence≥0.75 直接 ready
function enforce(card, opts) {
  const c = normalizeCard(card, opts);
  if (c.confidence >= 0.75) c.questions = [];
  for (const q of c.questions) {
    if (q.options.length < 2) q.options.push({ idx: q.options.length, label: '都可以' });
    q.recommended_idx = U.clamp(q.recommended_idx, 0, q.options.length - 1);
  }
  if (!c.tags.length) c.tags = c.genre_hypotheses.length ? c.genre_hypotheses : ['pop'];
  if (!c.mood.length) c.mood = ['中性'];
  return c;
}

// 词典兜底编译（确定性，confidence<0.5，流程不中断）
function fallbackCompile({ kind, input, payload }) {
  const parts = [];
  if (input && input.text) parts.push(input.text);
  if (input && input.scene_desc) parts.push(input.scene_desc);
  if (payload && payload.hint) parts.push(payload.hint);
  if (input && input.emotion) {
    const m = dict.EMOTION_MAP[String(input.emotion).toLowerCase()];
    if (m) parts.push(m);
  }
  const h = dict.heuristicIntent(parts.join('\n'));
  if (input && input.emotion) {
    const m = dict.EMOTION_MAP[String(input.emotion).toLowerCase()];
    if (m && !h.mood.includes(m)) h.mood.unshift(m);
  }
  const card = enforce({ ...h, questions: [], confidence: Math.min(h.confidence, 0.49) });
  card.questions = dict.defaultQuestions(card);
  if (card.confidence >= 0.75 || !card.questions.length) card.questions = [];
  return card;
}

// 编译入口：LLM 优先，失败→词典兜底（永不抛错中断流程）
async function compileIntent({ kind, input, payload }) {
  const userParts = [`来源：${kind === 'voice' ? '语音转写' : (kind === 'text' ? '用户原话' : '图像场景')}`];
  if (input && input.text) userParts.push('转写文本：' + input.text);
  if (input && input.emotion) userParts.push('情绪标签：' + input.emotion);
  if (input && Array.isArray(input.events) && input.events.length) userParts.push('音频事件：' + input.events.join(','));
  if (input && input.scene_desc) userParts.push('场景描述：' + input.scene_desc);
  if (input && input.duration) userParts.push('时长：' + input.duration + ' 秒');
  if (payload && payload.hint) userParts.push('补充：' + payload.hint);
  const messages = [
    { role: 'system', content: SYSTEM_PROMPT },
    { role: 'user', content: userParts.join('\n') },
  ];
  // 图像：qwen38-fp4 单端点兼顾多模态，content 带 image_url base64 data URL
  if (kind === 'image' && payload && payload.image_data_url) {
    messages[1] = { role: 'user', content: [
      { type: 'text', text: userParts.join('\n') },
      { type: 'image_url', image_url: { url: payload.image_data_url } },
    ] };
  }
  // v5.5.8：题量按卡分档。这条指令必须**在这里追加**而不是写死进 SYSTEM_PROMPT ——
  // 后者是三档共用的，写进常量就等于把存量三档一起放宽到三题。
  const cap = Number.isFinite(Number(payload && payload.ask_budget)) ? Math.trunc(Number(payload.ask_budget)) : 2;
  if (messages[0] && messages[0].role === 'system') {
    messages[0] = { role: 'system', content: messages[0].content + `\n本轮最多问 ${cap} 个澄清题；不足时宁可少问，不要凑数。` };
  }
  try {
    // 关思考的底气来自下面那道 `enforce`：输出被封闭词表与字段白名单卡着，它想多了也不多给分，
    // 只会多付思考 token（实测 6.8s→2.7s）。判词 V42-① 盯着请求体，别有人把这行"顺手改回开思考"。
    const text = await chatCompletionWithRetry(messages, null, { kind: 'intent.compile', thinking: false });
    const json = extractJson(text);
    if (!json) throw new U.ApiError('INTERNAL', '返回格式异常');
    const card = enforce({ ...json, confidence: U.clamp(json.confidence, 0.3, 1) }, { askBudget: cap });
    if (card.confidence < 0.75 && !card.questions.length) card.questions = dict.defaultQuestions(card, cap);
    card.gen_params = genParamsFromCard(card);
    return card;
  } catch (e) {
    const card = fallbackCompile({ kind, input, payload });
    card.gen_params = genParamsFromCard(card);
    return card;
  }
}

// 意图卡 → 生乐参数（intent generate 用）
function genParamsFromCard(card) {
  const sec = (() => {
    const m = /(\d+(?:\.\d+)?)\s*(s|秒|分钟|min|m)/i.exec(String(card.duration_hint || ''));
    if (m) {
      let v = Number(m[1]);
      if (/分钟|min|^m$/i.test(m[2])) v *= 60;
      return U.clamp(Math.round(v), config.gen.sec_min, config.gen.sec_max);
    }
    return config.gen.sec_default;
  })();
  return {
    mood: card.mood[0] || '',
    tags: (card.tags && card.tags.length ? card.tags : card.genre_hypotheses).slice(0, 5),
    bpm: card.bpm || null,
    sec,
    instrumental: card.vocal === 'instrumental',
    prompt: card.scene_desc || '',
  };
}

module.exports = {
  SYSTEM_PROMPT, AGENT_OUTPUT_RULES, AGENT_RULE_MARK, unsourcedDurationClaims, withOutputRules,
  chatCompletion, chatCompletionWithRetry, chatToolCall, chatToolCallStream,
  LLM_QUEUE_FULL,
  // 给判词用的接缝：请求体与闸的状态是"思考关没关、有没有把用户钉住"的唯一物证
  _test: {
    buildBody, acquireSlot, releaseSlot, LLM_QUEUE_FULL,
    gateState: () => ({ inflight: llmInflight, queued: llmWaiters.length }),
  },
  extractJson, normalizeCard, enforce, fallbackCompile, compileIntent, genParamsFromCard,
};
