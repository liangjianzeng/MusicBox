// V43 · 慢的时候不许多扣钱（契约 v5.12.5，2026-12-02 追加）
//
// 现场：AI 写词同步长在 POST /v1/intent/:id/generate 里（最长 120s），而端侧 Dio 的 receiveTimeout 是
// 30s（api_client.dart:99）。慢的时候按钮 30 秒就复活，用户再点一次 —— 旧代码的消费标记落在
// dispatchMusic **之后**（api/intent.js:540 旧行号），两次都过状态检查 ⇒ 两次 writeLyrics、两次派单；
// 又因为 AI 两次写的词不同，**幂等键也不同** ⇒ 不命中幂等 ⇒ 两单两扣（用户视角：点了一下，扣两次钱、
// 多出两首歌，而且屏上从头到尾没有任何一单）。这一族判词就是把这条路堵死。
//
// 纪律：假 LLM 必须真的被指到（见 v42 文件头那条教训 —— 测试进程里节点指错就会打在真 8090 上）。
'use strict';
const { describe, it, before, after } = require('node:test');
const assert = require('node:assert');
const http = require('node:http');
const path = require('node:path');
const H = require('./helpers.js');

let S, config, M;
const llm = { srv: null, port: 0, calls: [], script: [], idx: 0 };

function startFakeLLM() {
  const srv = http.createServer((req, res) => {
    let body = '';
    req.on('data', (d) => { body += d; });
    req.on('end', () => {
      const step = llm.script[Math.min(llm.idx, llm.script.length - 1)] || {};
      llm.idx++;
      let parsed = {};
      try { parsed = JSON.parse(body); } catch (e) { /* 原样记 */ }
      llm.calls.push(parsed);
      res.on('error', () => {});
      setTimeout(() => {
        res.writeHead(200, { 'content-type': 'application/json' });
        if (/\/models/.test(req.url)) return res.end(JSON.stringify({ object: 'list', data: [{ id: 'fake-llm' }] }));
        res.end(JSON.stringify({ choices: [{ message: { content: step.content || '' } }] }));
      }, step.delayMs || 0);
    });
  });
  return new Promise((r) => srv.listen(0, '127.0.0.1', () => r(srv)));
}
function resetLLM(script) { llm.calls = []; llm.script = script || []; llm.idx = 0; }
function dbWrite(ctx, sql, ...params) {
  const w = H.openWhiteDb(ctx.dbPath);
  try { w.prepare(sql).run(...params); } finally { try { w.close(); } catch (e) { /* noop */ } }
}

const lyricsOf = (hook) => JSON.stringify({
  title: hook,
  lyrics: ['[Verse]', hook + '把影子拉得好长', '我把心事折成一张车票', '车窗外的风替我说话', '没说出口的那些都算好',
    '[Chorus]', '那就唱吧唱到天亮', '让节拍替我走完这条街', '你在人声里慢慢靠近', '这一夜的光刚好够我勇敢'].join('\n'),
});

// 与 v41 同一条前置：上传参考曲 → 分析出谱（这条链真开起来要靠 replicaMode 灰度）
async function freshProfile(u) {
  const up = await S.api('POST', '/v1/replica/source/upload', {
    token: u.token,
    multipart: { fields: {}, files: [{ field: 'file', filename: 'ref.wav', data: H.makeSineWav({ sec: 12, freq: 440 }), contentType: 'audio/wav' }] },
  });
  assert.strictEqual(up.status, 200, '上传参考曲应 200，实际 ' + up.status + ' ' + up.text.slice(0, 140));
  const an = await S.api('POST', '/v1/replica/analyze', {
    token: u.token, json: { source: { kind: 'upload', ref: up.json.upload_id, title: '我的参考曲' } },
  });
  for (let i = 0; i < 60; i++) {
    const jr = await S.api('GET', '/v1/jobs/' + an.json.job_id, { token: u.token });
    if (['done', 'failed'].includes(jr.json && jr.json.status)) {
      const items = (await S.api('GET', '/v1/replica/profiles?job_id=' + an.json.job_id, { token: u.token })).json.items || [];
      assert.ok(items[0], '前置：谱必须建成，否则后面全是空转');
      return items[0];
    }
    await H.sleep(300);
  }
  assert.fail('分析 job 超时未落终态');
}
// 谱 → 建卡 → 答完题 → count=1，返回 intentId（generate 留给判词自己发，才测得出"重复点"）
async function readyIntent(u, prof) {
  const fb = await S.api('POST', '/v1/replica/profiles/' + prof.id + '/feedback', { token: u.token, json: { text: '照这份风格画像创作' } });
  assert.strictEqual(fb.status, 200, 'feedback 应 200，实际 ' + fb.status + ' ' + fb.text.slice(0, 160));
  const intentId = fb.json.intent_id;
  const qs = (fb.json.intent && fb.json.intent.questions) || [];
  await S.api('POST', '/v1/intent/' + intentId + '/answer', {
    token: u.token, json: { answers: qs.map((q) => ({ q_idx: q.q_idx, option_idx: q.recommended_idx })) },
  });
  const patched = await S.api('PATCH', '/v1/intent/' + intentId, { token: u.token, json: { count: 1 } });
  assert.strictEqual(patched.status, 200, '点改 count 应 200');
  return intentId;
}
const genCount = (userId) => S.db.all("SELECT COUNT(*) n FROM jobs WHERE user_id=? AND type='music'", userId)[0].n;
// 写词每跑一次都会往 audit 落一条 by='ai' 的记录：跑两次 = 白烧一台共享 GPU 的推理配额
const aiLyricRows = (intentId) => S.db.all("SELECT obj FROM audit WHERE kind='intent.lyrics' ORDER BY id")
  .map((r) => { try { return JSON.parse(r.obj); } catch (e) { return {}; } })
  .filter((o) => o.intent_id === intentId && o.by === 'ai');

describe('V43 · 理解服务慢的时候不许多扣钱（v5.12.5）', () => {
  before(async () => {
    llm.srv = await startFakeLLM();
    llm.port = llm.srv.address().port;
    process.env.MB_TEST_LLM_URL = 'http://127.0.0.1:' + llm.port + '/v1';
    S = await H.boot('V43');
    process.env.MB_VAR_ROOT = path.dirname(path.dirname(S.dbPath));
    for (const k of Object.keys(require.cache)) {
      if (/src[\\/]+server[\\/]+(config|core[\\/]+store|core[\\/]+modelnodes)\.js$/.test(k)) delete require.cache[k];
    }
    config = require('../../src/server/config');
    M = require('../../src/server/core/modelnodes');
    const lg = await S.api('POST', '/admin/login', { json: { username: 'admin', password: 'admin1234' } });
    const nc = await S.api('POST', '/admin/model-nodes', {
      token: lg.json && lg.json.token,
      json: { kind: 'llm', engine: 'fake-llm', endpoint: 'http://127.0.0.1:' + llm.port + '/v1', label: 'V43 假 LLM' },
    });
    const nodeId = nc.json && (nc.json.node && nc.json.node.id || nc.json.id);
    assert.ok(nodeId, '前置：注册假 llm 节点必须成功，实际 ' + nc.status + ' ' + nc.text.slice(0, 140));
    dbWrite(S, "UPDATE model_nodes SET endpoint=?, enabled=1, status='healthy' WHERE id=?",
      'http://127.0.0.1:' + llm.port + '/v1', nodeId);
    dbWrite(S, "DELETE FROM model_defaults WHERE kind='llm'");
    dbWrite(S, 'INSERT INTO model_defaults(kind,node_id,locked,created_at,updated_at) VALUES(?,?,0,?,?)',
      'llm', nodeId, new Date().toISOString(), new Date().toISOString());
    const live = M.resolveNode('llm') || {};
    assert.ok(String(live.endpoint || '').includes(':' + llm.port),
      '测试进程里的 llm 节点必须指假服务，实际 ' + JSON.stringify(live));
    const st = await S.api('POST', '/admin/config/features', {
      token: lg.json && lg.json.token, json: { key: 'replicaMode', enabled: 1, grayscale: 1 },
    });
    assert.strictEqual(st.status, 200, '前置：replicaMode 灰度必须开，实际 ' + st.status);
  });
  after(async () => {
    if (S) await S.close();
    if (llm.srv) { llm.srv.closeAllConnections && llm.srv.closeAllConnections(); llm.srv.close(); }
    delete process.env.MB_TEST_LLM_URL;
  });

  it('V43-① 写词还没回来时用户再点一次「生成」：只许一单、只许扣一次', async () => {
    const u = await S.newGuest();
    resetLLM([{ content: JSON.stringify({ moods: [], genres: [], style_words: [], voice: [], bpm_est: 86, summary: 'x', confidence: 0.5 }), delayMs: 0 }]);
    const prof = await freshProfile(u);
    const intentId = await readyIntent(u, prof);
    // 让第一次 generate 真的"卡在写词里"（假 LLM 3s 才回，模拟真机上 13~120s 的那段）
    resetLLM([{ content: lyricsOf('末班地铁'), delayMs: 3000 }]);
    const first = S.api('POST', '/v1/intent/' + intentId + '/generate', { token: u.token, json: {} });
    await H.sleep(500);                                   // 端侧 receiveTimeout 是 30s，用户早就又点了一次
    const second = await S.api('POST', '/v1/intent/' + intentId + '/generate', { token: u.token, json: {} });
    assert.strictEqual(second.status, 400,
      '第一次还在等 AI 写词时，第二次必须当场被拒（旧代码两次都过检查 ⇒ 两单两扣）：实际 '
      + second.status + ' ' + second.text.slice(0, 160));
    assert.ok(/重复提交|正在出歌|已经用过/.test(second.text || ''), '拒绝要把话说清楚：' + second.text.slice(0, 120));
    const g = await first;
    assert.strictEqual(g.status, 202, '第一次应当正常派单，实际 ' + g.status + ' ' + g.text.slice(0, 160));
    assert.ok(!g.json.idempotent, '第一次是真派单，不是幂等命中');
    assert.strictEqual(genCount(u.user.id), 1, '重复点一次，music job 必须还是 1 单，实际 ' + genCount(u.user.id));
    assert.strictEqual(aiLyricRows(intentId).length, 1,
      '重复点一次就多烧一轮推理：写词必须只跑过一次（共享 vLLM 上每一次都是别人的排队时间）');
    assert.strictEqual(llm.calls.filter((c) => /末班地铁|歌词|lyrics/.test(JSON.stringify(c))).length >= 1, true);
  });

  it('V43-② AI 写的词不进幂等键：同参数重复提交命中幂等，不二次扣费', async () => {
    const u = await S.newGuest();
    resetLLM([{ content: JSON.stringify({ moods: [], genres: [], style_words: [], voice: [], bpm_est: 86, summary: 'x', confidence: 0.5 }) }]);
    const prof = await freshProfile(u);
    const i1 = await readyIntent(u, prof);
    resetLLM([{ content: lyricsOf('霓虹') }]);
    const g1 = await S.api('POST', '/v1/intent/' + i1 + '/generate', { token: u.token, json: {} });
    assert.strictEqual(g1.status, 202, '第一次派单应 202，实际 ' + g1.status + ' ' + g1.text.slice(0, 160));
    assert.ok(!g1.json.idempotent && g1.json.credits_charged > 0, '第一次应当真扣费：' + JSON.stringify(g1.json));
    // 第二张卡：同一份谱、同一句诉求、同一个 count ⇒ 参数完全相同，只有 AI 现写的词不同
    const i2 = await readyIntent(u, prof);
    resetLLM([{ content: lyricsOf('雨夜') }]);
    const g2 = await S.api('POST', '/v1/intent/' + i2 + '/generate', { token: u.token, json: {} });
    assert.strictEqual(g2.status, 202, '第二次也应 202（幂等命中也是 202），实际 ' + g2.status + ' ' + g2.text.slice(0, 160));
    assert.strictEqual(g2.json.job_id, g1.json.job_id,
      'AI 换了一次说法就把幂等键换了 ⇒ 重复提交逃出幂等（这正是"点一下扣两次"的逃生门）：'
      + JSON.stringify({ first: g1.json, second: g2.json }));
    assert.strictEqual(g2.json.credits_charged, 0, '幂等命中不许再扣：' + JSON.stringify(g2.json));
    assert.strictEqual(genCount(u.user.id), 1, '同参数重复提交只该存在一单，实际 ' + genCount(u.user.id));
  });
});
