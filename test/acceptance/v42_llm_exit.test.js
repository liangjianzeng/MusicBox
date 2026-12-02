// V42 · 共享 vLLM 慢的时候，出口必须替用户挡（契约 v5.12，2026-12-02 追加）
// 断言源：CONTRACTS.md §v5.12.1–v5.12.4。
//
// 现场（两天里同一族烧了三次）：一台 DGX 上跑思考模型 qwen38-fp4，全仓 14 个 LLM 调用点共用一条
// /chat/completions。2026-12-02 实测（tmp/llm_thinking_probe.py，同一 prompt、思考开/关各 3 次）：
//   封闭词表映射  思考开 中位 6.8s（reasoning 中位 471 字）→ 思考关 中位 2.7s（reasoning 归零）
//   写一整首词    思考开 中位 16.5s（reasoning 中位 748 字）→ 思考关 中位 5.2s，两档抽检都含 [Verse]/[Chorus]
//   并发 4 路墙钟 13s ⇒ 瓶颈不是吞吐，是每条请求自己吐多少思考 token、以及在别人后面排多久。
// 真机代价：2026-11-30 K90 `detail='20'`（30s 天花板）、2026-12-01 小米13 `aborted@60000ms`（60s 天花板），
// 两次用户都拿到"空词 + 一首没人唱的歌"，而界面上写着「不填就由 AI 按这份风格画像自动写词」。
//
// 纪律：
//  · 假 LLM 由本文件自己起，回复与状态码逐条编程 —— 测的是"出口在慢/炸/挤时怎么办"，不是模型写得好不好。
//  · 闸的参数量级取毫秒级（排队上限 300ms、慢响应 2.5s），判词自己不许慢。
//  · 每条判词都要把闸的状态还原：漏一格，用久就永久堵死（V42-② 末尾就是钉这个的）。
'use strict';
const { describe, it, before, after } = require('node:test');
const assert = require('node:assert');
const http = require('node:http');
const H = require('./helpers.js');
const path = require('node:path');
// **延迟 require**（在 before 里 boot 之后才 require）：H.boot 只把 MB_VAR_ROOT 传给服务端子进程，
// 测试进程不接的话，这些模块里的 store/modelnodes 会去读默认 var/ —— 于是"假 LLM"判词其实打在
// 真 8090 与真库上（2026-12-02 就这么骗过我一次：404 来自真 vLLM 不认种子模型名，而假服务一条没收到）。
let config, I, L, R, M;

let S;
// script 逐次给：{status, content, delayMs}；用完就重复最后一条（"一直慢"与"一直炸"都能表达）
const llm = { srv: null, port: 0, calls: [], urls: [], script: [] };

function startFakeLLM() {
  const srv = http.createServer((req, res) => {
    let body = '';
    req.on('data', (d) => { body += d; });
    req.on('end', () => {
      const step = llm.script[Math.min(llm.idx, llm.script.length - 1)] || {};
      llm.idx++;
      let parsed = {};
      try { parsed = JSON.parse(body); } catch (e) { /* 原样记，判词自己会红 */ }
      llm.calls.push(parsed);
      llm.urls.push(req.url);
      res.on('error', () => {});            // 客户端 abort 之后 res.end 会炸，本文件故意 abort
      setTimeout(() => {
        // 任何路径都正常应答：节点探活(/models)、误路由(/、/v1) 都不该把假节点标成 unreachable
        // —— 一旦被标 unreachable，resolveNode 会悄悄掉回真 8090，这几条判词测的就是"今天真模型快不快"
        res.writeHead(step.status || 200, { 'content-type': 'application/json' });
        if (/\/models/.test(req.url)) return res.end(JSON.stringify({ object: 'list', data: [{ id: 'fake-llm' }] }));
        if ((step.status || 200) !== 200) return res.end(JSON.stringify({ error: { message: '上游炸了' } }));
        res.end(JSON.stringify({ choices: [{ message: { content: step.content || '' } }], usage: { completion_tokens: 100 } }));
      }, step.delayMs || 0);
    });
  });
  return new Promise((r) => srv.listen(0, '127.0.0.1', () => r(srv)));
}
// 白盒写库：helpers 的 db 门面只有 all（只读），写要走 openWhiteDb（同 v35/v17 的 dbWrite）
function dbWrite(ctx, sql, ...params) {
  const w = H.openWhiteDb(ctx.dbPath);
  try { w.prepare(sql).run(...params); } finally { try { w.close(); } catch (e) { /* noop */ } }
}
function resetLLM(script) { llm.calls = []; llm.urls = []; llm.script = script || []; llm.idx = 0; }

const GOOD_LYRICS = [
  '[Verse]', '街灯把影子拉得好长', '我把心事折成一张车票', '车窗外的风替我说话', '没说出口的那些都算好',
  '[Chorus]', '那就唱吧唱到天亮', '让节拍替我走完这条街', '你在人声里慢慢靠近', '这一夜的光刚好够我勇敢',
].join('\n');
const goodPayload = () => JSON.stringify({ title: '夜行的电', lyrics: GOOD_LYRICS });

// 归纳档的词必须逐字来自 catalog（closeToCatalog 是机械校验），所以词当场从词表里取，别硬写
let cat = {};
const w = (k, i) => ((cat[k] || [])[i] || {}).zh || '';
const goodProfile = () => JSON.stringify({
  moods: [w('moods', 0)].filter(Boolean), genres: [w('genres', 0)].filter(Boolean),
  style_words: [w('style_words', 0)].filter(Boolean), voice: [w('voice', 0)].filter(Boolean),
  bpm_est: 86, summary: '夜晚的流行', confidence: 0.7,
});

describe('V42 · 共享 vLLM 慢的时候，出口必须替用户挡（v5.12）', () => {
  before(async () => {
    llm.srv = await startFakeLLM();
    llm.port = llm.srv.address().port;
    process.env.MB_TEST_LLM_URL = 'http://127.0.0.1:' + llm.port + '/v1'; // boot 里读它当 MB_LLM_VLM_URL
    S = await H.boot('V42');
    // 让测试进程与服务端子进程看同一个 var：不接这一步，下面的判词就打在真模型与真库上（见文件头）
    // dbPath = <varDir>/db/musicbox.sqlite ⇒ 往上**两级**才是 varDir（写三级就指到 var-test/ 本身，
    // store 会当场新建一本空库给你：查不到节点、也不报错，只会悄悄掉回种子兜底）
    process.env.MB_VAR_ROOT = path.dirname(path.dirname(S.dbPath));
    // 光设 env 不够：helpers 在 boot 之前就把 config/store 拉进 require 缓存了，而 store 里
    // `if (db) return db` —— 一旦开过就永久认那本库。不摘缓存，这几条判词读写的就是生产 var/。
    for (const k of Object.keys(require.cache)) {
      if (/src[\\/]+server[\\/]+(config|core[\\/]+store|core[\\/]+modelnodes)\.js$/.test(k)) delete require.cache[k];
    }
    config = require('../../src/server/config');
    I = require('../../src/server/prompts/intent');
    L = require('../../src/server/prompts/lyricist');
    R = require('../../src/server/prompts/replica');
    M = require('../../src/server/core/modelnodes');
    cat = (require('../../src/server/prompts/dictionary').catalog() || {});
    // **必须把 llm 默认节点显式指到假端点**：resolveNode('llm') 是先查 DB 的，测试进程里不指过去
    // 就会掉回真 8090 —— 那这几条判词测的就是"今天这台真模型快不快"，慢与炸全都不由我编程。
    const lg = await S.api('POST', '/admin/login', { json: { username: 'admin', password: 'admin1234' } });
    const nc = await S.api('POST', '/admin/model-nodes', {
      token: lg.json && lg.json.token,
      json: { kind: 'llm', engine: 'fake-llm', endpoint: 'http://127.0.0.1:' + llm.port + '/v1', label: 'V42 假 LLM' },
    });
    const nodeId = nc.json && (nc.json.node && nc.json.node.id || nc.json.id);
    assert.ok(nodeId, '前置：注册假 llm 节点必须成功，否则整套判词空转。实际 ' + nc.status + ' ' + nc.text.slice(0, 160));
    dbWrite(S, "UPDATE model_nodes SET endpoint=?, enabled=1, status='healthy' WHERE id=?",
      'http://127.0.0.1:' + llm.port + '/v1', nodeId);   // 不信建节点时那次探活的结论
    dbWrite(S, "DELETE FROM model_defaults WHERE kind='llm'");
    dbWrite(S, 'INSERT INTO model_defaults(kind,node_id,locked,created_at,updated_at) VALUES(?,?,0,?,?)',
      'llm', nodeId, new Date().toISOString(), new Date().toISOString());
    // 这条断言专门堵"假服务一条没收到、判词却绿了"的那种自欺：节点必须真的指在假端口上
    const live = M.resolveNode('llm') || {};
    assert.ok(String(live.endpoint || '').includes(':' + llm.port),
      '测试进程里的 llm 节点必须指假服务，否则测的是真 8090 今天快不快。实际 ' + JSON.stringify(live));
  });
  after(async () => {
    if (S) await S.close();
    if (llm.srv) { llm.srv.closeAllConnections && llm.srv.closeAllConnections(); llm.srv.close(); }
    delete process.env.MB_TEST_LLM_URL;
  });

  it('V42-① 思考开关必须落到请求体上：只有 chat_template_kwargs 算数，默认不许变', () => {
    const on = I._test.buildBody({ engine: 'qwen38-fp4' }, [{ role: 'user', content: '你好' }], { kind: 't' });
    assert.strictEqual(on.chat_template_kwargs, undefined,
      '默认必须开思考 —— 全仓 14 个既有调用点一个字都不许被这次改动偷偷改掉行为');
    assert.strictEqual(on.max_tokens, 3000, '开思考时 max_tokens 要给推理留量（答案整体落在 reasoning）');
    const off = I._test.buildBody({ engine: 'qwen38-fp4' }, [{ role: 'user', content: '你好' }], { kind: 't', thinking: false });
    assert.deepEqual(off.chat_template_kwargs, { enable_thinking: false },
      '关思考只认 vLLM 这一个开关：把 temperature 调低、在 prompt 里写"别想"都不算关（本文件 chatToolCall 注释的实测结论）');
    assert.ok(off.max_tokens <= 1500, '无思考那一档不该再留 3000 思考预算：' + off.max_tokens);
  });

  it('V42-② 挤爆时快失败：排不上就立刻让上层兜底，不许把用户钉在超时上', async () => {
    const sMax = config.llmMaxConcurrent, sQ = config.llmQueueWaitMs;
    config.llmMaxConcurrent = 1; config.llmQueueWaitMs = 300;
    resetLLM([{ status: 200, content: '{"ok":1}', delayMs: 2500 }]);
    try {
      const held = I.chatCompletion([{ role: 'user', content: '占住这一路' }], 9000, { kind: 'v42.gate' });
      await new Promise((r) => setTimeout(r, 120));          // 让第一条真的把槽占住
      const t0 = Date.now();
      let code = null, waited = 0;
      try { await I.chatCompletion([{ role: 'user', content: '我排在后面' }], 9000, { kind: 'v42.gate' }); }
      catch (e) { code = e.code; waited = Date.now() - t0; }
      assert.strictEqual(code, I.LLM_QUEUE_FULL,
        '第二路必须拿到可识别的"排队排不上"，上层才分得清"挤"与"炸"，也不会继续白等');
      assert.ok(waited < 1500, `快失败就得真快：等了 ${waited}ms（闸 300ms，超时那一档 9000ms —— 等满就是把用户钉死）`);
      await held;
      assert.deepEqual(I._test.gateState(), { inflight: 0, queued: 0 },
        '闸漏一格，用久了就永久堵死（漏到 0 那天，全仓所有 AI 能力一起停摆且没人知道为什么）');
      const rows = S.db.all("SELECT obj FROM audit WHERE kind='llm.call' ORDER BY id DESC LIMIT 6")
        .map((r) => { try { return JSON.parse(r.obj); } catch (e) { return {}; } });
      assert.ok(rows.some((r) => r.ok === 0 && String(r.why).includes('LLM_QUEUE_FULL')),
        '「排不上」这件事必须查得到，否则运营只看到一堆降级，不知道是挤还是炸：' + JSON.stringify(rows));
    } finally {
      config.llmMaxConcurrent = sMax; config.llmQueueWaitMs = sQ;
    }
  });

  it('V42-③ 思考档被排队撞死时，必须在几秒内用无思考那一档兜出一版能唱的词', async () => {
    resetLLM([{ delayMs: 4000, content: goodPayload() }, { delayMs: 120, content: goodPayload() }]);
    const evts = [];
    const draft = await L.writeLyrics(
      { prompt: '深夜下班路过常去的便利店', mood: '夜晚', tags: ['流行'], voice: '女声', bpm: 86, sec: 60 },
      { timeoutMs: 900, cheapTimeoutMs: 6000, log: (why, detail) => evts.push({ why, detail }) },
    );
    assert.ok(draft && /\[Verse\]/.test(draft.lyrics || '') && /\[Chorus\]/.test(draft.lyrics || ''),
      '思考档等死了就交白卷？用户看到的是"点了没反应 + 一首没人唱的歌"（2026-12-01 小米13 真机）');
    assert.strictEqual(draft.fast, true, '兜出来的这一版必须标 fast，运营要分得开"AI 好好写的"与"抢救出来的"');
    assert.strictEqual(llm.calls.length, 2, '应当是"先好好写、再抢救"两档：' + llm.calls.length);
    assert.ok(!llm.calls[0].chat_template_kwargs, '第一档必须开思考（质量优先）');
    assert.deepEqual(llm.calls[1].chat_template_kwargs, { enable_thinking: false },
      '第二档必须真的把思考关掉 —— 只是再等一次同样的请求，等于在挤爆的 vLLM 上再加一路最贵的活');
    assert.strictEqual(evts.length, 0, '抢救成功不许记成失败（假账会让"AI 到底有没有在干活"永远查不准）');
  });

  it('V42-④ 归纳档一抖动就该换第二档，不该一次异常就把这张谱永久打成降级', async () => {
    resetLLM([{ status: 500, content: '上游炸了' }, { status: 200, content: goodProfile() }]);
    const prof = await R.synthProfile('标题：夜晚\n流派：female vocal pop, night\nBPM：86');
    assert.ok(prof, '旧代码在这里 catch 里直接 return null：一次 500 就跳过第二次重试，'
      + '这张谱永久走规则兜底，界面上留下一句"理解服务没走通"（2026-12-01 小米13：job 90.015s 正卡天花板）');
    assert.ok(Array.isArray(prof.features.moods) && prof.features.moods.length,
      '第二档要真给出可用的特征，不能是空壳：' + JSON.stringify(prof.features));
    assert.strictEqual(llm.calls.length, 2, '第一次异常之后必须还有第二次');
    assert.deepEqual(llm.calls[1].chat_template_kwargs, { enable_thinking: false },
      '第二次是不思考那一档：词本来就由 closeToCatalog 逐字校验，它想不多想也不多给分，只少付一倍思考 token');
  });

  it('V42-⑤ 每次调用都要在审计里留下"慢在哪一档"的数，以后调超时看数不靠真机碰运气', async () => {
    resetLLM([{ status: 200, content: '{"mood":["夜晚"]}' }]);
    await I.chatCompletion([{ role: 'user', content: '你好' }], 9000, { kind: 'v42.audit', thinking: false });
    const rows = S.db.all("SELECT obj FROM audit WHERE kind='llm.call' AND obj LIKE '%v42.audit%' ORDER BY id DESC LIMIT 1")
      .map((r) => { try { return JSON.parse(r.obj); } catch (e) { return null; } });
    assert.ok(rows.length, '一条 LLM 调用都没留下审计 = 这一族已经付过三次学费（20s→60s、30s→60s、60s→120s）还不够');
    const r = rows[0];
    for (const k of ['kind', 'ms', 'queue_ms', 'max_tokens', 'ok', 'thinking']) {
      assert.ok(Object.prototype.hasOwnProperty.call(r, k), `审计缺字段 ${k}：${JSON.stringify(r)}`);
    }
    assert.strictEqual(r.thinking, 0, '这条是显式关思考调的，审计必须记成 0（否则统计上看不出降级比例）');
    assert.strictEqual(r.ok, 1);
    assert.ok(Number.isFinite(r.ms) && Number.isFinite(r.queue_ms), '耗时与排队必须分开记：混在一起就永远分不清"挤"与"慢"');
  });
});
