// 智能体「没办成」这一侧的判定层（2026-11-28 离线降级整改）。
//
// 为什么单独一个文件：真机上那次拍桌子（截图顶部红横幅「连不上服务器 http://…：7900，
// 当前可使用本地…」，屏幕上却并排挂着两张绿卡「我翻出常用的做法 · 办好了」+ 一句自我介绍
// + 一句「这次我没能给出可用的答复。你把要求再说具体一点，我重新来一次。」）的根因不是某句
// 文案写坏了，是**判定缺失**：上游什么也没吐的时候，我们没有一个地方能说出「这一轮没拿到结果」。
// 于是空回复被当成"模型真的没话说"原样透回端侧，端侧再把它翻译成"你没说清楚"——
// 网络/模型故障被改写成了用户的表达能力问题。
//
// 本文件只做**判定**，一个字的用户文案都不写：
//  · 判定要能被单测钉死（不依赖 store / 网络 / 模型），所以它必须是个纯函数；
//  · 用户文案留在 `api/agent.js` 里 —— `scripts/verify_agent_ui.mjs` 的「智能体不许提钱」
//    机检只扫 agent.js 的字符串字面量，把文案搬来这里等于给红线开后门。
'use strict';

// 判定的输入形状（chatToolCall 的返回 + 一点上下文），全部容错：缺字段只当"没内容"，不抛。
// { content, reasoning, toolCalls[], finishReason }
function textOf(v) {
  return v == null ? '' : String(v).trim();
}

function toolCallCount(got) {
  const calls = got && Array.isArray(got.toolCalls) ? got.toolCalls : [];
  // 名字为空的调用单在 chatToolCall 里已被滤掉，这里再滤一次：一个"没有名字的工具调用"
  // 不是产物，把它算成"模型确实干了活"就会给一张空卡点亮绿灯。
  return calls.filter((c) => textOf(c && c.name)).length;
}

/// 这一轮上游到底给没给出可用的东西。
///
/// 返回 `null` = 有结果，照原样透传；否则返回 `{ reason, retryable }`，由调用方
/// （`api/agent.js`）换成一句实话 + 对应的 HTTP 码。**这里刻意不返回文案**。
///
/// 判据（每一条都对应真机上的一种"演"）：
///  · `tools_unsupported` —— 上游整轮没接住（旧行为：`got` 为 null 时端侧看到「模型不支持工具调用」）；
///  · `node_missing`      —— 连节点都没有，此时任何"在办"的样子都是演的；
///  · `upstream_error`    —— 上游自报 finish_reason=error；
///  · `content_filtered`  —— 内容线拦下：拦它的是我们，不是用户；
///  · `truncated_empty`   —— 被长度掐断且一个字没剩下（思考模型把预算全花在思考上是常态）；
///  · `empty_reply`       —— finish_reason=stop 却既无正文又无工具调用：这就是那句
///                           「你把要求再说具体一点」的产地，必须在这里被拦下。
function classifyLlmOutcome(got, ctx) {
  const opts = ctx || {};
  if (opts.nodeMissing) return { reason: 'node_missing', retryable: true };
  if (!got || typeof got !== 'object') return { reason: 'tools_unsupported', retryable: true };

  const finish = textOf(got.finishReason).toLowerCase();
  const content = textOf(got.content);
  const reasoning = textOf(got.reasoning);
  const calls = toolCallCount(got);

  if (calls > 0) return null; // 要动工具 = 有产物（卡片由端侧按工具真实结果点亮）
  if (content) return null;   // 有正文 = 有产物

  if (finish === 'error') return { reason: 'upstream_error', retryable: true };
  if (finish === 'content_filter') return { reason: 'content_filtered', retryable: true };
  if (finish === 'length') return { reason: 'truncated_empty', retryable: true };
  // 只有思考没有正文：这是本项目实测过的陷阱（想法落在 reasoning，正文为空）。
  // 它仍然算"没拿到结果" —— 端侧绝不允许拿 reasoning 冒充回复（方案附录 A）。
  if (reasoning) return { reason: 'empty_reply', retryable: true, thinkingOnly: true };
  return { reason: 'empty_reply', retryable: true };
}

// 上游故障到 HTTP 语义的映射。码不许一律 500：端侧是按码处置的
// （409 护栏不重试 / 413 先压缩 / 503 允许重试一次并如实告知 —— 见端侧 agent_transport.dart 那张表）。
const OUTCOME_HTTP = {
  node_missing: { status: 503, code: 'SERVICE_UNAVAILABLE' },
  tools_unsupported: { status: 503, code: 'SERVICE_UNAVAILABLE' },
  upstream_error: { status: 503, code: 'SERVICE_UNAVAILABLE' },
  content_filtered: { status: 502, code: 'UPSTREAM_REJECTED' },
  truncated_empty: { status: 503, code: 'SERVICE_UNAVAILABLE' },
  empty_reply: { status: 503, code: 'SERVICE_UNAVAILABLE' },
};

function outcomeHttp(reason) {
  return OUTCOME_HTTP[reason] || { status: 503, code: 'SERVICE_UNAVAILABLE' };
}

// 连不上上游（fetch 直接抛）也算"没拿到结果"，而且**绝不许把英文异常原样贴给用户**。
// 真机上这条是：`chatToolCall` 里 fetch 抛 ECONNREFUSED → 一路上抛 → 路由层兜成
// 500 INTERNAL + `connect ECONNREFUSED 127.0.0.1:9`。端侧 `_serverMessage` 取到这句英文
// 贴进气泡，用户看到的就是"跟卡死了一样"（端侧 agent_bootstrap.dart 那句「这一步没交上去」
// 只有在服务端**没给 message** 时才生效）。
// 判据刻意写宽：上游是怎么个死法不重要，重要的是"我们这边没结果"这件事要说人话。
const UPSTREAM_NET_RE = /ECONNREFUSED|ECONNRESET|ENOTFOUND|EAI_AGAIN|EHOSTUNREACH|ENETUNREACH|ETIMEDOUT|ESOCKETTIMEDOUT|socket hang up|fetch failed|aborted|network|timeout/i;

function classifyUpstreamError(err) {
  const code = String((err && (err.code || err.name)) || '');
  const msg = String((err && err.message) || err || '');
  const aborted = /abort/i.test(code) || /abort/i.test(msg);
  return {
    reason: 'upstream_error',
    retryable: true,
    timedOut: aborted || /ETIMEDOUT|ESOCKETTIMEDOUT|timeout/i.test(msg),
    upstream_code: code.slice(0, 40),
    upstream_message: msg.slice(0, 160),
    looksLikeNetwork: UPSTREAM_NET_RE.test(code + ' ' + msg),
  };
}

/// 智能体此刻**真的**能干什么。给 `GET /v1/agent/status` 用。
///
/// 刻意只回**事实位**，不回句子：句子是端侧的（它要连同「改地址 / 重试」两颗钮一起排布），
/// 而且离线时端侧根本拿不到服务端写的句子 —— 那边只能靠端侧自己那份实话（见端侧
/// `engine/agent_offline_copy.dart`）。这里回句子只会制造第二份会互相打脸的文案。
///
/// `llmReady` 是**三态**，这一条是刻意的，别改成布尔：
///  · `true`  —— 有依据说它现在能答（最近一次探针判 healthy）；
///  · `false` —— 有依据说它现在不能（没配端点 / 探针判 unreachable）；
///  · `null`  —— **没依据**：节点从没探过、或探出 degraded。
/// 「没依据」绝不允许折算成"能"，也不该被端侧渲染成"服务挂了" —— 所以单独给 `unverified`。
/// 判据缺失时装成健康，就是这次拍桌子的原罪；判据缺失时装成故障，是另一种不诚实。
///
/// can/cannot 的取值是稳定的机器名，端侧按名翻人话；新增一项要同时改端侧对照表。
const AGENT_CAPABILITIES = ['answer', 'plan', 'tools', 'ticket'];

function capabilityBrief(facts) {
  const f = facts || {};
  const ready = f.llmReady === true;
  const unverified = f.llmReady == null;
  const can = [];
  const cannot = [];
  for (const c of AGENT_CAPABILITIES) (ready ? can : cannot).push(c);
  // 联网检索还有独立的运营闸：关了就明说不能，别让用户去拧一个拧不动的把手。
  if (ready && f.webSearchOn === false) {
    const i = can.indexOf('tools');
    if (i >= 0) can.splice(i, 1);
    if (!cannot.includes('tools')) cannot.push('tools');
  }
  return {
    ok: ready,
    unverified,
    reason: ready ? 'ready' : String(f.reason || (unverified ? 'llm_unverified' : 'llm_unreachable')),
    llm_ready: ready ? true : (unverified ? null : false),
    can,
    cannot,
    // 端侧据此决定「重试」钮点下去之后隔多久再探一次；null = 已经能干活，不必等。
    retry_after_ms: ready ? null : (Number(f.retryAfterMs) > 0 ? Number(f.retryAfterMs) : 15000),
  };
}

module.exports = {
  classifyLlmOutcome, classifyUpstreamError, outcomeHttp, capabilityBrief, AGENT_CAPABILITIES,
};
