// V41 · AI 写词（契约 v5.11，2026-11-30 追加）
// 断言源：CONTRACTS.md §v5.11.1–v5.11.6。
//
// 由来（真机 2026-11-30，发起人原话「否则 AI 能力白做的么」）：复刻档人声出歌时歌词框是空的，
// 而意图卡这条链的参数白名单里压根没有 lyrics —— 用户点了「人声演唱」、等了半天，拿到一首
// 执行器按 v5.6.14 如实降级出来的纯音乐。端侧现在敢在歌词框上写「不填就由 AI 按这份风格画像
// 自动写词」，就必须有这套判词证明那句话**真能兑现**（契约 v5.6.14：界面承诺必须有实现兜着）。
//
// 纪律：
//  · **假 LLM 由本文件自己起**（不连真模型，闸门里不许靠网络）：MB_TEST_LLM_URL 在 boot 之前
//    指到本机假服务，回复内容由每条判词各自编程 —— 测的是"服务端拿到什么就怎么办"，
//    不是"模型写得好不好"。
//  · 每条判词独立 guest：/v1/replica/* 按用户限流（6 次/60s），共用必然互爆（v38 文件头同一教训）。
//  · 执行器护栏（没歌词不许拿 instrumental:false 骗引擎）由 v40_vocal_honesty.test.js 在
//    runMusic 那一层钉死；本文件只管"服务端有没有把词真填进载荷"与"失败了有没有如实留空 + 记审计"。
'use strict';
const { describe, it, before, after } = require('node:test');
const assert = require('node:assert');
const http = require('node:http');
const H = require('./helpers.js');

let S;
// 假理解服务：本文件唯一 LLM 出口。每条判词编程 content / status，并核对"它真被叫了几次"。
const llm = { srv: null, port: 0, calls: [], content: '', status: 200, delayMs: 0 };

// 一份"能唱"的词：带 [Verse]/[Chorus] 段落标记 + 足够行数（闸门 MIN_LINES=4）
const GOOD_LYRICS = [
  '[Verse]',
  '街灯把影子拉得好长',
  '我把心事折成一张车票',
  '车窗外的风替我说话',
  '没说出口的那些都算好',
  '[Chorus]',
  '那就唱吧唱到天亮',
  '让节拍替我走完这条街',
  '你在人声里慢慢靠近',
  '这一夜的光刚好够我勇敢',
].join('\n');
const goodPayload = () => JSON.stringify({ title: '夜行的电', lyrics: GOOD_LYRICS });

function startFakeLLM() {
  const srv = http.createServer((req, res) => {
    let body = '';
    req.on('data', (d) => { body += d; });
    req.on('end', () => {
      const reply = () => {
        if (!/chat\/completions/.test(req.url)) { res.writeHead(404); return res.end('nope'); }
        let parsed = {};
        try { parsed = JSON.parse(body); } catch (e) { /* 原样记，判词自己会红 */ }
        llm.calls.push(parsed);
        if (llm.status !== 200) {
          res.writeHead(llm.status, { 'content-type': 'application/json' });
          return res.end(JSON.stringify({ error: { message: '上游炸了' } }));
        }
        res.writeHead(200, { 'content-type': 'application/json' });
        res.end(JSON.stringify({ choices: [{ message: { content: llm.content } }] }));
      };
      // delayMs：模拟"思考模型 + 和别人抢同一个 vLLM"的慢响应（真机 2026-11-30 实测一轮词
      // 13~18s，排队时更久）—— V41-⑦ 靠它验超时没有拍脑袋设短
      if (llm.delayMs) setTimeout(reply, llm.delayMs); else reply();
    });
  });
  return new Promise((r) => srv.listen(0, '127.0.0.1', () => r(srv)));
}

function resetLLM(o) {
  llm.calls = [];
  llm.content = (o && o.content) || '';
  llm.status = (o && o.status) || 200;
  llm.delayMs = (o && o.delayMs) || 0;   // 必须一起归零，否则一条慢响应会毒到后面所有判词
}

// —— 复刻谱（upload 源最快：不需要 generate→adopt 全链，FakeExecutor 直接产谱）——
async function freshProfile(u) {
  const up = await S.api('POST', '/v1/replica/source/upload', {
    token: u.token,
    multipart: {
      fields: {},
      files: [{ field: 'file', filename: 'ref.wav', data: H.makeSineWav({ sec: 12, freq: 440 }), contentType: 'audio/wav' }],
    },
  });
  assert.strictEqual(up.status, 200, '上传参考音频应 200，实际 ' + up.status + ' ' + up.text.slice(0, 160));
  const an = await S.api('POST', '/v1/replica/analyze', {
    token: u.token, json: { source: { kind: 'upload', ref: up.json.upload_id, title: '我的参考曲' } },
  });
  assert.strictEqual(an.status, 202, 'upload 源分析应 202，实际 ' + an.status + ' ' + an.text.slice(0, 160));
  for (let i = 0; i < 60; i++) {
    const jr = await S.api('GET', '/v1/jobs/' + an.json.job_id, { token: u.token });
    const st = jr.json && jr.json.status;
    if (st === 'done' || st === 'failed') {
      const items = (await S.api('GET', '/v1/replica/profiles?job_id=' + an.json.job_id, { token: u.token })).json.items || [];
      const prof = items[0];
      assert.ok(prof, '前置：谱必须建成（分析 job=' + st + '），否则后面全是空转');
      return prof;
    }
    await H.sleep(300);
  }
  assert.fail('分析 job 超时未落终态');
}

// 谱 → feedback（可带歌词）→ 答完推荐项 → 点改 count=1 → generate。返回 {intentId, gen}
async function toGenerate(u, prof, opts) {
  const o = opts || {};
  const body = { text: '照这份风格画像创作' };
  if (o.lyrics) body.lyrics = o.lyrics;
  const fb = await S.api('POST', '/v1/replica/profiles/' + prof.id + '/feedback', { token: u.token, json: body });
  assert.strictEqual(fb.status, 200, 'feedback 应 200，实际 ' + fb.status + ' ' + fb.text.slice(0, 200));
  const intentId = fb.json.intent_id;
  const qs = (fb.json.intent && fb.json.intent.questions) || [];
  const answers = qs.map((q) => {
    if (o.instrumental) {
      const idx = (q.options || []).findIndex((op) => /纯音乐|无人声|不要人声/.test(op.label || ''));
      if (idx >= 0) return { q_idx: q.q_idx, option_idx: idx };
    }
    return { q_idx: q.q_idx, option_idx: q.recommended_idx };
  });
  const ans = await S.api('POST', '/v1/intent/' + intentId + '/answer', { token: u.token, json: { answers } });
  assert.ok(['ready', 'clarifying'].includes(ans.json.status), '答题后状态应可见，实际 ' + ans.json.status);
  const patched = await S.api('PATCH', '/v1/intent/' + intentId, { token: u.token, json: { count: 1 } });
  assert.strictEqual(patched.status, 200, '点改 count 应 200，实际 ' + patched.status + ' ' + patched.text.slice(0, 160));
  const gen = await S.api('POST', '/v1/intent/' + intentId + '/generate', { token: u.token, json: {} });
  return { intentId, fb, gen };
}

async function waitJob(jobId, token) {
  for (let i = 0; i < 60; i++) {
    const jr = await S.api('GET', '/v1/jobs/' + jobId, { token });
    const st = jr.json && jr.json.status;
    if (st === 'done' || st === 'failed') return st;
    await H.sleep(300);
  }
  return 'timeout';
}

// 只数**写词**那一路的调用：意图卡链路上还有别的 LLM 用途（出题/归纳），把它们算进来
// 就等于把"AI 写词白烧了几次"这条判词交给了别人的行为 —— 用 SYSTEM 的身份标记认出我们自己
const lyricistCalls = () => llm.calls.filter((c) => JSON.stringify(c.messages || []).includes('中文流行歌词作者'));

const payloadOf = (jobId) => JSON.parse((S.db.all('SELECT payload FROM jobs WHERE id=?', jobId)[0] || {}).payload || '{}');
const lyricsAudit = (intentId) => S.db.all("SELECT obj FROM audit WHERE kind='intent.lyrics' ORDER BY id")
  .map((r) => { try { return JSON.parse(r.obj); } catch (e) { return {}; } })
  .filter((o) => o.intent_id === intentId);

describe('V41 · AI 写词：界面那句「不填就由 AI 写」必须有实现兜着（v5.11）', () => {
  before(async () => {
    llm.srv = await startFakeLLM();
    llm.port = llm.srv.address().port;
    process.env.MB_TEST_LLM_URL = 'http://127.0.0.1:' + llm.port + '/v1'; // boot 里读它当 MB_LLM_VLM_URL
    S = await H.boot('V41');
    S.executor.transcodeMode = 'real'; // boot 默认 'park'（给资金断言免竞态），不切真转码 music job 永远停在 running
    // 复刻整条链在 replicaMode 灰度关时一律 404（v5.7.2 不给探测面）—— 不开就是全线空转
    const lg = await S.api('POST', '/admin/login', { json: { username: 'admin', password: 'admin1234' } });
    const st = await S.api('POST', '/admin/config/features', {
      token: lg.json && lg.json.token, json: { key: 'replicaMode', enabled: 1, grayscale: 1 },
    });
    assert.strictEqual(st.status, 200, '前置：replicaMode 灰度必须开起来，实际 ' + st.status + ' ' + st.text.slice(0, 160));
  });
  after(async () => {
    if (S) await S.close();
    if (llm.srv) { llm.srv.closeAllConnections && llm.srv.closeAllConnections(); llm.srv.close(); }
    delete process.env.MB_TEST_LLM_URL;
  });

  it('V41-① 人声 + 空歌词：AI 真出词，载荷里就有带段落标记的词，审计记 by=ai', async () => {
    resetLLM({ content: goodPayload() });
    const u = await S.newGuest();
    const prof = await freshProfile(u);
    const { intentId, gen } = await toGenerate(u, prof, {});
    assert.strictEqual(gen.status, 202, '出歌应 202，实际 ' + gen.status + ' ' + gen.text.slice(0, 200));
    assert.strictEqual(await waitJob(gen.json.job_id, u.token), 'done', 'music job 应 done');

    const payload = payloadOf(gen.json.job_id);
    const lyrics = String(payload.lyrics || '');
    assert.ok(/\[Verse\]/i.test(lyrics) && /\[Chorus\]/i.test(lyrics),
      '人声单没歌词时必须由 AI 补出带段落标记的词，实际载荷 lyrics=' + JSON.stringify(payload.lyrics));
    assert.strictEqual(lyricistCalls().length, 1,
      '一次出歌只该叫一次写词（叫两次=失败重试在白烧算力，叫零次=这句承诺根本没兑现）');
    // 不是随便写：喂给模型的素材里必须有这张谱的场景（否则"按这份画像写词"是假话）
    const asked = JSON.stringify(lyricistCalls()[0].messages || {});
    const card = (await S.api('GET', '/v1/intent/' + intentId, { token: u.token })).json;
    const scene = String((card && card.scene_desc) || '');
    if (scene) {
      assert.ok(asked.includes(scene), '写词请求必须带上这张画像的场景句，实际没带：' + scene.slice(0, 40));
    }
    const audit = lyricsAudit(intentId);
    assert.ok(audit.some((a) => a.by === 'ai' && a.ok === true),
      '审计必须答得出"这首的词是谁写的"：' + JSON.stringify(audit));
  });

  it('V41-② 用户自己写了词：原样为准，一个字不许被 AI 词顶掉，且一次都不叫模型', async () => {
    resetLLM({ content: goodPayload() });
    const u = await S.newGuest();
    const prof = await freshProfile(u);
    const mine = '[Verse]\n我自己写的第一行\n我自己写的第二行\n[Chorus]\n副歌也是我写的\n不该出现 AI 的句子';
    const { intentId, gen } = await toGenerate(u, prof, { lyrics: mine });
    assert.strictEqual(gen.status, 202, '出歌应 202，实际 ' + gen.status + ' ' + gen.text.slice(0, 200));
    assert.strictEqual(await waitJob(gen.json.job_id, u.token), 'done', 'music job 应 done');
    const payload = payloadOf(gen.json.job_id);
    assert.ok(String(payload.lyrics || '').includes('我自己写的第一行'),
      '用户词必须原样进载荷（v5.11.5：用户词 > AI 词），实际=' + JSON.stringify(payload.lyrics));
    assert.ok(!String(payload.lyrics || '').includes('夜行的电') &&
      !String(payload.lyrics || '').includes('唱到天亮'), 'AI 的词一丝都不许混进用户已填的歌词里');
    assert.strictEqual(lyricistCalls().length, 0, '用户已经写了词还去叫写词 = 白烧算力，还可能把用户的词挤掉');
    const audit = lyricsAudit(intentId);
    assert.ok(audit.some((a) => a.by === 'user' && a.ok === true),
      '审计要能区分词是谁写的（用户词被记成 ai 就是假账）：' + JSON.stringify(audit));
  });

  it('V41-③ 理解服务炸了：歌词如实留空、出歌不许被打挂、审计记 why=unavailable', async () => {
    resetLLM({ status: 500 }); // 上游 5xx → chatCompletion 抛错
    const u = await S.newGuest();
    const prof = await freshProfile(u);
    const { intentId, gen } = await toGenerate(u, prof, {});
    assert.strictEqual(gen.status, 202,
      'AI 写词失败不许把整次出歌打成 4xx/5xx —— 那是用户没犯的错，实际 ' + gen.status + ' ' + gen.text.slice(0, 200));
    assert.strictEqual(await waitJob(gen.json.job_id, u.token), 'done', '写词失败之后 job 仍应正常跑完');
    const payload = payloadOf(gen.json.job_id);
    assert.ok(!payload.lyrics, '没写成词就必须留空，让执行器按 v5.6.14 如实降级为纯音乐，实际=' + JSON.stringify(payload.lyrics));
    const audit = lyricsAudit(intentId);
    assert.ok(audit.some((a) => a.by === 'ai' && a.ok === false && a.why === 'unavailable'),
      '失败要留得下证据（运营一句 SQL 就知道 AI 到底有没有在干活）：' + JSON.stringify(audit));
  });

  it('V41-④ 模型吐废词（没段落标记）：闸门拦下，不许把一坨散文当歌词送进引擎', async () => {
    resetLLM({ content: JSON.stringify({ title: '废词一首', lyrics: '今天天气不错\n我们出去走走\n随便说点什么\n反正没人听' }) });
    const u = await S.newGuest();
    const prof = await freshProfile(u);
    const { intentId, gen } = await toGenerate(u, prof, {});
    assert.strictEqual(gen.status, 202, '废词不该把出歌打成错误，实际 ' + gen.status);
    assert.strictEqual(await waitJob(gen.json.job_id, u.token), 'done');
    assert.ok(!payloadOf(gen.json.job_id).lyrics,
      '没有 [Verse]/[Chorus] 的文本进引擎就是被硬唱的一坨字 —— 必须作废留空');
    const audit = lyricsAudit(intentId);
    assert.ok(audit.some((a) => a.why === 'malformed'),
      '废词要记 malformed（与"服务不可达"分开，否则运营看不出是模型在胡说）：' + JSON.stringify(audit));
  });

  it('V41-⑤ 机器写的词命中词库：就地作废，不许把用户的出歌打成 400', async () => {
    resetLLM({ content: JSON.stringify({ title: '带毒词', lyrics: '[Verse]\n' + H.WORD_A + '\n第二行\n[Chorus]\n第三行\n第四行' }) });
    const u = await S.newGuest();
    const prof = await freshProfile(u);
    const { intentId, gen } = await toGenerate(u, prof, {});
    assert.strictEqual(gen.status, 202,
      'AI 写出不该出现的词是模型的错，不是用户的错 —— 出歌不许 400，实际 ' + gen.status + ' ' + gen.text.slice(0, 200));
    assert.strictEqual(await waitJob(gen.json.job_id, u.token), 'done');
    const payload = payloadOf(gen.json.job_id);
    assert.ok(!payload.lyrics, '命中词库的词必须整首作废');
    assert.ok(!JSON.stringify(payload).includes(H.WORD_A), '违禁词不许以任何形式落到载荷里');
    const audit = lyricsAudit(intentId);
    assert.ok(audit.some((a) => a.why === 'moderation_block'),
      '审核拦截要单独记账：' + JSON.stringify(audit));
  });

  it('V41-⑥ 用户选了纯音乐：一次都不许叫模型（AI 能力不许白做，也不许白烧）', async () => {
    resetLLM({ content: goodPayload() });
    const u = await S.newGuest();
    const prof = await freshProfile(u);
    const { intentId, gen } = await toGenerate(u, prof, { instrumental: true });
    assert.strictEqual(gen.status, 202, '纯音乐出歌应 202，实际 ' + gen.status + ' ' + gen.text.slice(0, 200));
    assert.strictEqual(await waitJob(gen.json.job_id, u.token), 'done');
    assert.strictEqual(lyricistCalls().length, 0, '没人唱还去写词 = 白烧一次算力，也说明"要不要写"根本没看用户的选择');
    const payload = payloadOf(gen.json.job_id);
    assert.strictEqual(payload.instrumental, true, '纯音乐必须照发 instrumental:true，实际=' + JSON.stringify(payload.instrumental));
    assert.ok(!payload.lyrics, '纯音乐不该带歌词');
    assert.deepStrictEqual(lyricsAudit(intentId), [], '没写词就不该留写词审计（留了就是假账）');
  });

  it('V41-⑦ 等待时长必须跟着"思考模型"那条已踩过坑的数走，不许拍脑袋', async () => {
    // 真机 2026-11-30（K90 / 8090 上是思考模型，答案整体落在 reasoning）：一轮词实测 13~18s，
    // 还常和 replica 分析抢同一个 vLLM。本模块首版把超时写死 30s，真机上稳定
    // `why=unavailable detail=20`（DOMException ABORT_ERR=20）—— 假引擎测不出来，因为假引擎秒回。
    const L = require('../../src/server/prompts/lyricist');
    const cfg = require('../../src/server/config');
    assert.ok(L._test.defaultTimeoutMs() >= (cfg.llmTimeoutMs || 60000),
      `写词的超时（${L._test.defaultTimeoutMs()}ms）不许短于仓库给思考模型定的单轮 LLM 超时`
      + `（config.llmTimeoutMs=${cfg.llmTimeoutMs}ms，2026-11-23 就因推理耗时从 20s 上调过）。`
      + '设回 30s 的后果是：真机上 AI 写词永远不生效，而界面那句「不填就由 AI 写」还在。');
    // 2026-12-01 小米13（98fc9410）真机二次打回：对齐到 60s 之后**还是**超时 ——
    // 审计 `why='unavailable' detail='aborted@60000ms'`，载荷 lyrics 空、instrumental=false。
    // 共享 vLLM 同时还跑着 replica 分析（它自己的天花板是 90s，见 prompts/replica.js:72 的实测教训）。
    // 空闲 13~18s ≠ 排队 13~18s：写一整首能唱的词，60s 属于贴脸。这条把下限钉到 120s。
    assert.ok(L._test.defaultTimeoutMs() >= 120000,
      `写词超时不许低于 120s（真机 2026-12-01 实测 60s 仍被排队撞死：aborted@60000ms），`
      + `当前=${L._test.defaultTimeoutMs()}ms`);

    // ① 真等，不是等两秒就放弃：慢 4s 的模型仍要把词写出来（走真实链路，命中的是本文件假 LLM）
    resetLLM({ content: goodPayload(), delayMs: 4000 });
    const u = await S.newGuest();
    const prof = await freshProfile(u);
    const { gen } = await toGenerate(u, prof, {});
    assert.strictEqual(gen.status, 202);
    assert.strictEqual(await waitJob(gen.json.job_id, u.token), 'done');
    assert.ok(/\[Verse\]/.test(payloadOf(gen.json.job_id).lyrics || ''),
      '慢 4s 就写不出词 = 用户界面上那句「不填由 AI 自动写」是空话');
    resetLLM({ content: goodPayload() });   // 延迟必须撤掉，别毒到后面的判词

    // ② 等死了，审计要写得懂 —— 真机首版把 AbortError 记成一串 "20"，害人多排两轮。
    //    这里**故意不直调 writeLyrics**：判词进程里的 resolveNode('llm') 指的是真模型 8090
    //    （这条判词自己撞出来的），闸门里不许打真模型，所以钉它的纯函数形态。
    const abort = new Error('This operation was aborted');
    abort.name = 'AbortError';
    assert.strictEqual(L._test.unavailableReason(abort, 60000), 'aborted@60000ms',
      '超时要写清"等死了、等了多久"，不许留个数字码让人猜');
    const domish = new Error('aborted'); domish.code = 20;   // undici 把 AbortError 的 code 落成 20
    assert.strictEqual(L._test.unavailableReason(domish, 60000), 'aborted@60000ms',
      'DOMException 形态的 ABORT_ERR(code=20) 也要认出来');
    assert.strictEqual(L._test.unavailableReason(new Error('fetch failed'), 60000), 'fetch failed',
      '真连不上与等死了必须分得开（否则运营看不出该重启执行器还是该改超时）');
  });
});
