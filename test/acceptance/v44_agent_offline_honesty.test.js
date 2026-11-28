// V44 · 智能体「离线了还装作在干活」——降级不许演（契约 v5.9 追加，2026-11-28 真机拍桌子）。
//
// 现场：手机顶部红横幅「连不上服务器 http://100.81.83.59:7900，当前可使用本地…」，
// 同屏却挂着两张绿卡「我翻出常用的做法 · 办好了」+ 一句自我介绍「你好！我是 MusicBox 的创作助手…」
// + 一句「这次我没能给出可用的答复。你把要求再说具体一点，我重新来一次。」
// 老板三句判词：①没有执行中的反馈、跟卡死了一样 ②顶部那堆"我翻出常用"不知所谓 ③感觉干不了活。
//
// 本文件锁死**服务端**这一侧的诚实（端侧那半在 src/app/test/agent_offline_honesty_test.dart）：
//  ① 上游没吐东西 = **我们的故障**，不许折成"模型真的没话说"，更不许折成"用户没说清楚"；
//  ② 故障话术必须点名"我们没拿到结果"、必须留一颗还能点的「重试」，且一个字不提钱；
//  ③ 上游连不上时的英文异常原文（connect ECONNREFUSED …）绝不许当答复发给用户；
//  ④ /v1/agent/status 只回事实位，且"没探过"不许冒充"能干活"（三态，null ≠ true）。
//
// 全部确定性：判定层是纯函数；上游一跳用桩替换 `prompts/intent.chatToolCall`，不联网、不起模型。
'use strict';
const { describe, it, before, after } = require('node:test');
const assert = require('node:assert');
const H = require('./helpers.js');

const T = require('../../src/server/core/agent_truth');
const A = require('../../src/server/api/agent');
const P = require('../../src/server/prompts/intent');

// 与 scripts/verify_agent_ui.mjs 同一张禁词表（那边扫 agent.js 的字面量，这里扫**语义**：
// 机检只认"字符串里有没有"，认不出"把网络故障说成用户的锅"这种句子）。
const PRICE_WORDS = ['⚡', '积分', '余额', '额度', '单价', '合计', '花钱', '扣费', '付费',
  '充钱', '充值', '花费', '价格', '计费', '收费', '钱', '扣', '费用', '成本', '免费', '涨价', '折扣'];
// 把故障推给用户的说法（真机那句就是这一类），一律不许出现在故障话术里。
const USER_BLAME = [/把要求再说具体/, /再说清楚一点/, /请?你?说得不够/, /表达不清楚/, /换个说法再问/];

function reply(got, finish) {
  return Object.assign({ content: '', reasoning: '', toolCalls: [], finishReason: finish || 'stop' }, got || {});
}
function call(name) { return { id: 'c1', name, arguments: '{}' }; }

describe('V44-① 上游有没有吐出东西：判定层（纯函数，无 store / 无网络）', () => {
  it('有正文 = 有产物，照原样透传', () => {
    assert.strictEqual(T.classifyLlmOutcome(reply({ content: '好，就按这三条来' })), null);
  });

  it('正文空但要动工具 = 有产物（工具卡由端侧按真实结果点亮，不许误杀）', () => {
    assert.strictEqual(T.classifyLlmOutcome(reply({ toolCalls: [call('load_skill')] }, 'tool_calls')), null);
  });

  it('"工具调用"里连个名字都没有 = 不算产物（否则会给一张空卡亮绿灯）', () => {
    const bad = T.classifyLlmOutcome(reply({ toolCalls: [{ id: 'c1', name: '  ' }] }, 'tool_calls'));
    assert.ok(bad, '无名工具调用必须判成没结果');
    assert.strictEqual(bad.reason, 'empty_reply');
  });

  it('只有思考、正文空、也没调工具 = 判成没结果（真机那条假客套的产地）', () => {
    const bad = T.classifyLlmOutcome(reply({ reasoning: '用户在问歌，我应该先问三题…' }));
    assert.ok(bad, 'reasoning 不是答复：它只许折叠留痕，永不当回复（方案附录 A）');
    assert.strictEqual(bad.reason, 'empty_reply');
    assert.strictEqual(bad.thinkingOnly, true, '要能区分"只想不答"与"整轮空转"，运营才知道去关思考还是去查模型');
  });

  it('finish_reason 三类故障各自归名，不许糊成一类', () => {
    assert.strictEqual(T.classifyLlmOutcome(reply({}, 'error')).reason, 'upstream_error');
    assert.strictEqual(T.classifyLlmOutcome(reply({}, 'content_filter')).reason, 'content_filtered');
    assert.strictEqual(T.classifyLlmOutcome(reply({}, 'length')).reason, 'truncated_empty');
  });

  it('上游整轮没接住 / 连节点都没有 = 两类不同的没结果，且都可重试', () => {
    const a = T.classifyLlmOutcome(null, {});
    assert.strictEqual(a.reason, 'tools_unsupported');
    assert.strictEqual(a.retryable, true);
    const b = T.classifyLlmOutcome(reply({}), { nodeMissing: true });
    assert.strictEqual(b.reason, 'node_missing');
    assert.strictEqual(b.retryable, true);
  });

  it('每条没结果都映射到可重试的 5xx（端侧是按码处置的：503 才允许原样重试一次）', () => {
    for (const reason of ['node_missing', 'tools_unsupported', 'upstream_error', 'content_filtered', 'truncated_empty', 'empty_reply']) {
      const http = T.outcomeHttp(reason);
      assert.ok(http.status >= 500 && http.status < 600, `${reason} 必须 5xx，实际 ${http.status}`);
      assert.notStrictEqual(http.status, 500, `${reason} 不许兜成 500 INTERNAL —— 那是端侧唯一不会给人出路的一档`);
      assert.ok(http.code, `${reason} 必须带业务 code`);
    }
  });
});

describe('V44-② 故障话术：是"我们没拿到结果"，并且必须留一颗钮', () => {
  const reasons = ['node_missing', 'tools_unsupported', 'upstream_error', 'content_filtered', 'truncated_empty', 'empty_reply'];

  it('六条实话齐全，一条都不缺（缺一条就会退回端侧那句甩锅文案）', () => {
    for (const r of reasons) assert.ok(A.AGENT_FAIL[r], `AGENT_FAIL.${r} 必须有`);
  });

  it('每条都点名「重试」：收口之后屏幕上必须还剩一颗能点的钮', () => {
    for (const r of reasons) {
      const msg = A.AGENT_FAIL[r];
      assert.ok(msg.includes('重试'), `${r} 没给重试的出路：${msg}`);
    }
  });

  it('每条都把锅认在我们这边，一条都不许推回用户的表达能力', () => {
    for (const r of reasons) {
      const msg = A.AGENT_FAIL[r];
      assert.ok(/我们这边|我这边|我没|我这一步/.test(msg), `${r} 没说清是谁的故障：${msg}`);
      for (const re of USER_BLAME) {
        assert.ok(!re.test(msg), `${r} 把故障说成了用户没说清楚（命中 ${re}）：${msg}`);
      }
    }
  });

  it('一个字都不提钱（与 verify_agent_ui 同一张表；那边扫字面量，这里防语义绕过）', () => {
    for (const r of reasons) {
      for (const w of PRICE_WORDS) {
        assert.ok(!A.AGENT_FAIL[r].includes(w), `${r} 里出现钱的字样「${w}」：${A.AGENT_FAIL[r]}`);
      }
    }
  });

  it('noResultError / noResultFrame 同一句实话：两条通路不许各写一个版本', () => {
    for (const r of reasons) {
      const err = A.noResultError(r);
      const frame = A.noResultFrame(r);
      assert.strictEqual(err.message, frame.message, `${r} 整段与流式的文案分叉了`);
      assert.strictEqual(err.httpStatus, T.outcomeHttp(r).status, `${r} 的 HTTP 码与判定层不一致`);
    }
  });
});

describe('V44-③ 上游连不上：英文异常原文绝不许贴进气泡', () => {
  const saved = P.chatToolCall;
  const p = {
    user: { id: 'u_v44' }, session: { id: 's_v44' }, messages: [{ role: 'user', content: '来首歌' }],
    tools: [], maxTokens: 512, thinking: false, turnIndex: 0, stream: false, messageCount: 1,
  };
  after(() => { P.chatToolCall = saved; });

  it('fetch 抛 ECONNREFUSED → 503 + 人话 + 重试，原文只进日志', async () => {
    P.chatToolCall = async () => { throw new Error('connect ECONNREFUSED 127.0.0.1:9'); };
    let err = null;
    try { await A.askUpstream(p); } catch (e) { err = e; }
    assert.ok(err, '异常必须抛出去，不许悄悄回一个空答复（那才是"演"）');
    assert.ok(/^[A-Z_]+$/.test(String(err.code)), '必须是业务 code，不是裸 Error');
    assert.ok(String(err.message).includes('重试'), `故障话术必须留一颗钮：${err.message}`);
    assert.ok(!/[a-zA-Z]{5,}/.test(String(err.message).replace(/ECONNREFUSED/g, '')),
      `发给用户的句子里不许有英文原文：${err.message}`);
    assert.strictEqual(err.httpStatus, 503, '连不上上游按 503：端侧只会对 503 允许重试一次');
  });

  it('超时（This operation was aborted）单独可归因，文案仍是人话', async () => {
    P.chatToolCall = async () => { const e = new Error('This operation was aborted'); e.name = 'AbortError'; throw e; };
    const f = A.upstreamFrame(await P.chatToolCall().catch((e) => e));
    assert.strictEqual(f.reason, 'upstream_error');
    assert.strictEqual(f.timed_out, true, '超时要能单独查出来：日志里那一串 aborted 就是它');
    assert.ok(f.upstream_message.toLowerCase().includes('abort'), '上游原文留在日志字段里给运营查');
    assert.ok(f.message.includes('重试'), '给用户的那句仍然是人话 + 一颗钮');
    assert.ok(!/abort|ECONN|ETIMEDOUT/i.test(f.message), `发给用户的句子里不许有原文残片：${f.message}`);
  });

  it('上游正常返回时 askUpstream 原样交回，不做任何加工', async () => {
    const ok = reply({ content: '好', toolCalls: [] });
    P.chatToolCall = async () => ok;
    const got = await A.askUpstream(p);
    assert.strictEqual(got, ok, '正常轮次一个字都不许改（包括 usage 读数）');
  });
});

describe('V44-④ /v1/agent/status：只回事实，"没依据"不许冒充"能干活"', () => {
  it('三态判读：null = 没探过 = 不许说能', () => {
    const unknown = T.capabilityBrief({ llmReady: null });
    assert.strictEqual(unknown.ok, false);
    assert.strictEqual(unknown.llm_ready, null);
    assert.strictEqual(unknown.unverified, true);
    assert.deepStrictEqual(unknown.can, [], '没有依据时一个能力都不许报');
    assert.deepStrictEqual(unknown.cannot, ['answer', 'plan', 'tools', 'ticket']);
    assert.ok(unknown.retry_after_ms > 0, '没依据也要给一个"隔多久再试"，端侧那颗钮才有着落');

    const down = T.capabilityBrief({ llmReady: false, reason: 'llm_unreachable' });
    assert.strictEqual(down.ok, false);
    assert.strictEqual(down.llm_ready, false);
    assert.strictEqual(down.reason, 'llm_unreachable');

    const up = T.capabilityBrief({ llmReady: true });
    assert.strictEqual(up.ok, true);
    assert.deepStrictEqual(up.can, ['answer', 'plan', 'tools', 'ticket']);
    assert.strictEqual(up.retry_after_ms, null);
  });

  it('检索闸关了就从 can 里摘掉，换成 cannot：不许给用户一个拧不动的把手', () => {
    const off = T.capabilityBrief({ llmReady: true, webSearchOn: false });
    assert.ok(!off.can.includes('tools'), '联网检索被关了还报"能"，就是骗用户去点');
    assert.ok(off.cannot.includes('tools'));
  });
});

describe('V44-⑤ 真路由：探针不开放探测、也不冒充健康', () => {
  let S, adminToken, guest, flagOn = false;

  before(async () => {
    S = await H.boot('V44-offline');            // 测试环境 LLM 恒不可达（helpers 里指向 127.0.0.1:9）
    adminToken = (await S.api('POST', '/admin/login', { json: { username: 'admin', password: 'admin1234' } })).json.token;
    guest = await S.newGuest();
  });
  after(async () => {
    if (adminToken && flagOn) {
      await S.api('POST', '/admin/config/features', { token: adminToken, json: { key: 'createAgentMode', enabled: false, grayscale: 0 } });
    }
    if (S) await S.close();
  });

  it('灰度关时探针也 404：没开放的能力不该被探到', async () => {
    await S.api('POST', '/admin/config/features', { token: adminToken, json: { key: 'createAgentMode', enabled: false, grayscale: 0 } });
    flagOn = false;
    const r = await S.api('GET', '/v1/agent/status', { token: guest.token });
    assert.strictEqual(r.status, 404, '灰度关必须 404，不给"接口存在但被拒"的探测面（与全站同一口径）');
  });

  it('灰度开：探针 200，且没探过上游时 ok=false / can 为空（不许冒充能干活）', async () => {
    await S.api('POST', '/admin/config/features', { token: adminToken, json: { key: 'createAgentMode', enabled: true, grayscale: 1 } });
    flagOn = true;
    const r = await S.api('GET', '/v1/agent/status', { token: guest.token });
    assert.strictEqual(r.status, 200, '开放之后探针要能用，实际 ' + r.status + ' ' + r.text.slice(0, 160));
    const b = r.json || {};
    assert.strictEqual(b.agent_enabled, true);
    assert.strictEqual(b.ok, false, '测试环境的 LLM 从没被探针判过 healthy，这里必须是"不能说能干活"');
    assert.deepStrictEqual(b.can, []);
    assert.deepStrictEqual(b.cannot, ['answer', 'plan', 'tools', 'ticket']);
    assert.ok(typeof b.reason === 'string' && b.reason.length > 0, '要给出人可读的判据名，端侧才知道怎么措辞');
    assert.ok(Number(b.retry_after_ms) > 0, '必须回一个重试间隔');
    for (const w of PRICE_WORDS) assert.ok(!JSON.stringify(b).includes(w), `探针里出现钱的字样「${w}」`);
  });

  it('未登录拿不到探针（它是能力位，不是匿名可查的公共信息）', async () => {
    const r = await S.api('GET', '/v1/agent/status', {});
    assert.ok(r.status === 401 || r.status === 403, '未登录应 401/403，实际 ' + r.status);
  });
});
