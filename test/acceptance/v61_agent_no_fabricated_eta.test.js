// V61 · 智能体不许自己编交付时长（缺陷 B，2026-11-29 小米13 `98fc9410` 真机取证）。
//
// 现场：同一个位置连着两轮各编一个数 ——
//   第一轮「已经开始排队了，这次会出 3 条候选（约 3 分钟一首）」（`62-r2-confirm.png` 那一段）
//   第二轮「已经开始排队了，这次会出 3 条候选（约 45 秒一条）」（`65-r3-failed.png` 1:1 裁条核对）
// 服务端全程**没有**给它任何一个可引用的 ETA：`/v1/agent/*` 里唯一的时长读数是
// `PROPOSAL_TOOLS[...].est().minutes`（整批粗估，写进票面 `est_minutes` 给界面看，
// 不进模型可见的任何载荷），对不上 3 分钟/首，也对不上 45 秒/条 —— 那是编的，
// 和我们已经砍掉的"呼吸转圈里的假预计时长"同一类。
//
// 这一份锁死**服务端 prompt 层**这一侧（端侧那半在 `src/app/test/agent_job_terminal_test.dart`）：
//  ① 真机那两句必须被"无来源时长"判据抓到（判词抓得住，缺陷才跑得掉）；
//  ② 判据不许误伤正当参数（任务单上「大约 180 秒」是歌曲时长，那是数据，可以说）；
//  ③ prompt 层必须写着这条禁令，措辞与"只说实话"一致（拿不准就说拿不准）；
//  ④ 规矩确实挂在 `/v1/agent/llm` 的转发上，而且幂等（同一回合不念两遍）；
//  ⑤ **判据只用于判，不许变成新的过滤器** —— 生产链路里谁拿它改文案，这条就红。
//
// 全部确定性：不联网、不起模型、不起服务（`MB_VAR_ROOT` 在跑的时候给独立目录）。
'use strict';
const { describe, it } = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');

const P = require('../../src/server/prompts/intent');
const A = require('../../src/server/api/agent');

const ROOT = path.resolve(__dirname, '..', '..');
const read = (rel) => fs.readFileSync(path.join(ROOT, rel), 'utf8');

// 与 scripts/verify_agent_ui.mjs、v44 同一张禁词表（红线：智能体里一个字不提钱）。
const PRICE_WORDS = ['⚡', '积分', '余额', '额度', '单价', '合计', '花钱', '扣费', '付费',
  '充钱', '充值', '花费', '价格', '计费', '收费', '钱', '扣', '费用', '成本', '免费', '涨价', '折扣'];

// 真机原话（从 1:1 裁条里逐字抄的，不许改字 —— 判词钉的是真实产出）。
const FABRICATED = [
  '已经开始排队了，这次会出 3 条候选（约 3 分钟一首）。',
  '已经开始排队了，这次会出 3 条候选（约 45 秒一条）。正在办，出来我会告诉你。',
];

// 正当句子：参数里的时长（来自任务单）、以及不带预估的收尾 —— 一条都不许被抓。
const LEGIT = [
  '好，就按这版做：安静专注、纯音乐，大约 180 秒，出 3 条候选。',
  '任务单上写着这首歌 180 秒，条数 3 条。',
  '这一批已经交给后台了，屏幕上那一行会跟着后台的回话改。',
  '后台回了失败：MOCK_FAIL。你再点一次「重试」。',
];

describe('V61-① 真机那两句"无来源时长"必须被判据抓到', () => {
  for (const [i, line] of FABRICATED.entries()) {
    it(`第 ${i + 1} 轮那句原话被抓到（附原因，不许是空命中）`, () => {
      const hits = P.unsourcedDurationClaims(line);
      assert.ok(hits.length > 0, `判词没抓到真机原话：${line}`);
      assert.ok(hits.every((h) => h.why && h.why.length > 0), '命中必须说清抓到的是什么');
      assert.ok(hits.some((h) => /\d/.test(h.text)), '必须把那个被编出来的数字本身抓出来');
    });
  }
  it('「推进到 60%」这种没有依据的进度百分比也抓得住', () => {
    assert.ok(P.unsourcedDurationClaims('这条已经推进到 60% 了，再等一下就好。').length > 0);
    assert.ok(P.unsourcedDurationClaims('后台说还在排队，我这边没有依据说还要多久。').length === 0,
      '老实说"没有依据"的句子不许被打红 —— 判词要逼人说实话，不是逼人不说话');
  });
});

describe('V61-② 判据不许误伤有来源的数（那是参数，不是预估）', () => {
  for (const line of LEGIT) {
    it(`正当句不被抓：${line.slice(0, 18)}…`, () => {
      assert.deepStrictEqual(P.unsourcedDurationClaims(line), [],
        `误伤了有来源的句子：${line} —— 拿判据咬正当参数与编数一样坏`);
    });
  }
});

describe('V61-③ 服务端 prompt 层必须写着这条禁令（措辞＝只说实话）', () => {
  const rules = String(P.AGENT_OUTPUT_RULES || '');
  it('规矩存在，并且点名禁止时长 / ETA / 进度百分比', () => {
    assert.ok(rules.length > 40, 'AGENT_OUTPUT_RULES 没落地（空壳不算写了）');
    for (const need of ['不许承诺', '时长', '进度百分比', '编数']) {
      assert.ok(rules.includes(need), `prompt 层缺「${need}」这条：${need}`);
    }
  });
  it('拿不准就直说拿不准 —— 与今天定过的"只说实话"同一口径', () => {
    assert.ok(rules.includes('拿不准'), '必须给出"直说拿不准"这条出路，而不是只禁止');
    assert.ok(rules.includes('没依据') || rules.includes('没有依据'),
      '必须点明"没有依据就不许报数"');
  });
  it('分清两种数：歌曲时长（参数，可说）vs 还要多久（预估，没说就不许说）', () => {
    assert.ok(/180\s*秒/.test(rules) && rules.includes('这首歌'),
      '没写清"任务单上的秒数是参数"这一条，模型会连正当参数也不敢念');
  });
  it('红线：规矩本身一个字不提钱', () => {
    for (const w of PRICE_WORDS) assert.ok(!rules.includes(w), `prompt 里出现钱的字样「${w}」`);
  });
});

describe('V61-④ 规矩真的挂在 /v1/agent/llm 的转发上（幂等，不多念一遍）', () => {
  it('端侧没送 system：服务端补一条，位置在最前', () => {
    const got = P.withOutputRules([{ role: 'user', content: '来首歌' }]);
    assert.strictEqual(got.length, 2, '补一条 system，不多不少');
    assert.strictEqual(got[0].role, 'system');
    assert.ok(String(got[0].content).includes(P.AGENT_RULE_MARK), '补的那条必须是我们的规矩');
    assert.strictEqual(got[1].content, '来首歌', '用户那句话一个字都不许动');
  });
  it('端侧已送 system：并进那一条里，条数不变、位置不变', () => {
    const got = P.withOutputRules([
      { role: 'system', content: '你是 MusicBox 的创作助手' },
      { role: 'user', content: '来首歌' },
    ]);
    assert.strictEqual(got.length, 2, '不许多加一条（条数膨胀会挤掉历史）');
    assert.ok(String(got[0].content).startsWith('你是 MusicBox 的创作助手'), '端侧那份必须原样保留');
    assert.ok(String(got[0].content).includes(P.AGENT_RULE_MARK), '我们的规矩并进同一条 system');
  });
  it('幂等：同一回合重放两遍，规矩只有一份（同一条念两遍是"念两遍"那一族）', () => {
    const once = P.withOutputRules([{ role: 'system', content: '甲' }]);
    const twice = P.withOutputRules(once);
    assert.strictEqual(twice.length, once.length);
    assert.strictEqual(twice[0].content, once[0].content);
    const markCount = String(once[0].content).split(P.AGENT_RULE_MARK).length - 1;
    assert.strictEqual(markCount, 1, `规矩被念了 ${markCount} 遍`);
  });
  it('源码锁：`prepareLlmTurn` 里确实调了它（写了函数没人调＝修了等于没修）', () => {
    const src = read('src/server/api/agent.js');
    const body = src.slice(src.indexOf('async function prepareLlmTurn'));
    assert.ok(body.slice(0, 3000).includes('withOutputRules('),
      'api/agent.js 的 prepareLlmTurn 没有挂 withOutputRules()');
  });
});

describe('V61-⑤ 判据只用于判 —— 不许长成新的过滤器', () => {
  it('生产链路里没有任何地方拿 unsourcedDurationClaims 改文案', () => {
    const haystacks = [
      ['src/server/api/agent.js', read('src/server/api/agent.js')],
      ['src/server/index.js', read('src/server/index.js')],
      ['src/app/lib/features/agent/ui/agent_view_model.dart',
        read('src/app/lib/features/agent/ui/agent_view_model.dart')],
      ['src/app/lib/features/agent/engine/agent_offline_copy.dart',
        read('src/app/lib/features/agent/engine/agent_offline_copy.dart')],
    ];
    for (const [rel, src] of haystacks) {
      assert.ok(!src.includes('unsourcedDurationClaims'),
        `${rel} 里出现了 unsourcedDurationClaims —— 判据被拿去改模型的话了（这条路今天已被否掉一次）`);
    }
  });
  it('端侧也没有"用判据砍服务器回话"的字符串手术（agentLooksLikeSelfIntro 那一族不许复活）', () => {
    const vm = read('src/app/lib/features/agent/ui/agent_view_model.dart');
    assert.ok(!vm.includes('agentLooksLikeSelfIntro('),
      '端侧又拿判据审查服务器回话了 —— 修源头，不修嘴');
  });
});

describe('V61-⑥ 服务端确实没给它 ETA —— 那两个数是编的，不是引用我们的', () => {
  it('服务端唯一的时长读数是"整批"粗估，对不上真机那两个数', () => {
    const est = A.PROPOSAL_TOOLS['music.propose_generate'].est({ count: 3 });
    assert.ok(typeof est.minutes === 'number' && est.minutes > 0,
      '票面那个整批粗估必须存在（它是服务端唯一的时长读数，且只给界面看）');
    // 真机：约 3 分钟一首 ×3 = 9 分钟；约 45 秒一条 ×3 = 2.25 分钟。都对不上整批读数。
    assert.notStrictEqual(est.minutes, 9, '模型那个"3 分钟一首"不是从我们的读数来的');
    assert.ok(Math.abs(est.minutes - 2.25) > 0.001, '模型那个"45 秒一条"也不是');
    assert.ok(!('seconds_per_candidate' in est) && !('eta_sec' in est),
      '服务端压根没有"每条多少秒"这种字段可供它引用');
  });
});
