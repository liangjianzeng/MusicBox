// V50 · 积分总开关（2026-11-29）：「关 = 不拦但账照记；开 = 与今天逐字节一致」的两侧钉子。
//
// 为什么两个 describe 各起一个 server：判据是**进程级**的（env 总闸 + feature key），
// 同一进程里翻来翻去会互相污染；各起一套（各自独立 var-test 目录）才测的是真开关状态。
//   · ON  侧：MB_CREDITS_ENFORCED=1 —— 断言的全是"今天的既有行为"（400 CREDITS_NOT_ENOUGH /
//     402 BUDGET_EXCEEDED + paused / 409 SESSION_BROKEN / fail→refund 到账）。这一侧红了，
//     说明开关把老行为改漂了，"以后开回来做积分单独验证"的前提就没了。
//   · OFF 侧：MB_CREDITS_ENFORCED 显式置空（= 交回运营 feature key，其种子为关）——
//     余额 0 也要能出票/派单/生成/试听，同时 credits_cost·est_credits·审计行·留痕一个都不能少，
//     且**不许退一笔从没扣过的钱**（这是关掉校验最容易被忽略的资损面）。
// 契约形状：/v1/credits 的 balance/daily_quota/daily_used/prices/items 必须照常返回真值
//   （关校验 ≠ 删字段/置 null —— 端侧还在读它），所以两侧都钉形状。
'use strict';
const { describe, it, before, after } = require('node:test');
const assert = require('node:assert');
const H = require('./helpers.js');

const ENFORCED_ON = { MB_CREDITS_ENFORCED: '1' };
// 显式空串：helpers 会把 process.env 整包带进子进程，不清空的话本文件在 MB_CREDITS_ENFORCED=1 下
// 跑起来会"关不掉"（config.envStr 与 gate.envPin 都把空串当未设）。
const ENFORCED_OFF = { MB_CREDITS_ENFORCED: '' };

let ON, OFF;             // 两套 boot 上下文
let ON_BOOT_LOG = '', OFF_BOOT_LOG = ''; // 启动日志快照（helpers 的 log 环形缓冲会被后续请求挤掉，必须在 before 里就取走）
const ADMIN_TOKEN = new Map();           // 登录有限流，每个 boot 上下文只登一次

function dbWrite(ctx, sql, ...params) {
  const db = H.openWhiteDb(ctx.dbPath);
  try { db.prepare(sql).run(...params); } finally { try { db.close(); } catch (e) { /* noop */ } }
}
function one(ctx, sql, ...params) { return ctx.db.all(sql, ...params)[0] || null; }
function n(ctx, sql, ...params) { const r = one(ctx, sql, ...params); return Number((r && r.n) || 0); }
function sumDelta(ledger) { return (ledger.rows || []).reduce((s, r) => s + r.delta, 0); }
async function admin(ctx) {
  if (ADMIN_TOKEN.get(ctx)) return ADMIN_TOKEN.get(ctx);
  const r = await ctx.api('POST', '/admin/login', { json: { username: 'admin', password: 'admin1234' } });
  assert.strictEqual(r.status, 200, 'V50 前置：管理员登录应 200，实际 ' + r.status + ' ' + r.text.slice(0, 160));
  ADMIN_TOKEN.set(ctx, r.json.token);
  return r.json.token;
}
async function setFlag(ctx, token, key, enabled, grayscale) {
  const r = await ctx.api('POST', '/admin/config/features', {
    token, json: { key, enabled, grayscale: grayscale === undefined ? (enabled ? 1 : 0) : grayscale },
  });
  assert.strictEqual(r.status, 200, 'V50 前置：设置 ' + key + ' 应 200，实际 ' + r.status + ' ' + r.text.slice(0, 160));
  return r.json.flag;
}
// 把测试账号余额调到目标值（走运营调额接口 —— 绝不在被测代码里加清零逻辑，账本链照走）
async function tuneBalance(ctx, guest, target) {
  await ctx.credits(guest.token); // 先触发每日发放落账，否则种子会被 daily_expire 吞
  const now = (await ctx.credits(guest.token)).balance;
  if (now === target) return target;
  const r = await ctx.api('POST', '/admin/credits/adjust', {
    token: await admin(ctx), json: { user_id: guest.user.id, delta: target - now, reason: 'v50_fixture' },
  });
  assert.strictEqual(r.status, 200, 'V50 前置：调额应 200，实际 ' + r.status + ' ' + r.text.slice(0, 160));
  const after = (await ctx.credits(guest.token)).balance;
  assert.strictEqual(after, target, 'V50 前置：余额应调到 ' + target + '，实际 ' + after);
  return after;
}
// MV 项目（带 2 镜）：与 V13 同法 —— work 白盒种子 + 白盒播镜，不依赖 adopt/transcode 链
async function mvProject(ctx, guest, opts) {
  opts = opts || {};
  await ctx.credits(guest.token);
  if (opts.grant) ctx.seedLedger(guest.user.id, opts.grant);
  const workId = ctx.seedWork(guest.user.id, { lyrics: '' });
  const r = await ctx.api('POST', '/v1/mv/projects', {
    token: guest.token, json: { work_id: workId, character: { gender: 'f', source: 'ai' } },
  });
  assert.strictEqual(r.status, 201, 'V50 前置：建 MV 项目应 201，实际 ' + r.status + ' ' + r.text.slice(0, 200));
  const pid = r.json.project.id;
  const ids = [];
  for (let i = 1; i <= (opts.shots || 2); i++) ids.push(ctx.seedMvShot(pid, { seq: i, kind: 'story', status: 'draft' }));
  return { pid, workId, ids };
}
function bypassRows(ctx, userId) {
  return ctx.db.all('SELECT * FROM credit_bypass WHERE user_id=? ORDER BY rowid ASC', userId);
}
function auditBypassed(ctx) {
  return ctx.db.all("SELECT * FROM audit WHERE kind='credits_bypassed' ORDER BY rowid ASC");
}

// ————————————————————————————— 开：与今天一模一样 —————————————————————————————
describe('V50-A 积分校验=开（MB_CREDITS_ENFORCED=1）· 行为不得漂一个字节', () => {
  before(async () => { ON = await H.boot('V50A', { env: ENFORCED_ON }); ON_BOOT_LOG = ON.log(); });
  after(async () => { if (ON) await ON.close(); });

  it('V50-A① 余额 0 派单被拦：400 CREDITS_NOT_ENOUGH、不建 job、无放行留痕', async () => {
    const g = await ON.newGuest();
    await tuneBalance(ON, g, 0);
    const r = await ON.generate(g.token, { mode: 'simple', prompt: H.uniq('v50a1'), sec: 15, count: 3 });
    assert.strictEqual(r.status, 400, '开关开着，余额 0 派单必须仍 400（今天的行为），实际 ' + r.status + ' ' + r.text.slice(0, 200));
    assert.strictEqual(r.json && r.json.code, 'CREDITS_NOT_ENOUGH', '错误码必须是 CREDITS_NOT_ENOUGH，实际 ' + JSON.stringify(r.json));
    assert.match(r.json.message || '', /积分不足/, '文案必须仍是"积分不足"那句，实际 ' + (r.json && r.json.message));
    assert.strictEqual(n(ON, 'SELECT COUNT(*) n FROM jobs WHERE user_id=?', g.user.id), 0, '被拦时不得留下 job');
    assert.strictEqual(bypassRows(ON, g.user.id).length, 0, '开关开着却写了放行留痕 = 判据漏了');
    assert.strictEqual(auditBypassed(ON).length, 0, '开关开着 audit 里不许出现 credits_bypassed');
  });

  it('V50-A② 正常扣分链照旧：50→5、credits_charged=45、账本 Σdelta==balance', async () => {
    const g = await ON.newGuest();
    const r = await ON.generate(g.token, { mode: 'simple', prompt: H.uniq('v50a2'), sec: 15, count: 3 });
    assert.strictEqual(r.status, 202, '余额够时必须 202，实际 ' + r.status + ' ' + r.text.slice(0, 200));
    assert.strictEqual(r.json.credits_charged, 45, 'credits_charged 必须仍是 15×3=45，实际 ' + r.json.credits_charged);
    assert.strictEqual((await ON.credits(g.token)).balance, 5, '扣分后余额必须仍是 50-45=5，实际 ' + (await ON.credits(g.token)).balance);
    const led = ON.db.ledgerRows(g.user.id);
    assert.ok(!led.error, '白盒读账本失败：' + led.error);
    assert.strictEqual(sumDelta(led), 5, 'Σdelta 必须仍等于 balance（复式记账不变量），Σ=' + sumDelta(led));
    assert.ok(led.rows.some((x) => x.reason === 'gen' && x.delta === -45), '必须有一条 -45 的 gen 扣分账，实际 ' + JSON.stringify(led.rows));
  });

  it('V50-A③ 失败自动退款照做：+cost 的 refund 行、余额回补', async () => {
    const g = await ON.newGuest();
    const stale = ON.db.all("SELECT id FROM jobs WHERE type='music' AND status NOT IN ('done','failed','canceled')").map((x) => x.id);
    ON.executor.planFail({ type: 'music', code: 'MOCK_ENGINE_ERROR', times: 3, message: 'V50 模拟失败', exclude: stale });
    try {
      const r = await ON.generate(g.token, { mode: 'simple', prompt: H.uniq('v50a3'), sec: 15, count: 1 });
      assert.strictEqual(r.status, 202, '前置派单应 202，实际 ' + r.status + ' ' + r.text.slice(0, 200));
      assert.strictEqual((await ON.credits(g.token)).balance, 35, '前置：扣 15 后应 35，实际 ' + (await ON.credits(g.token)).balance);
      const job = await ON.waitForJob(g.token, r.json.job_id, { timeoutMs: 60000 });
      assert.strictEqual(job.status, 'failed', '连败 3 次后应 failed，实际 ' + job.status);
      assert.strictEqual((await ON.credits(g.token)).balance, 50, '开关开着时失败必须全额退到 50，实际 ' + (await ON.credits(g.token)).balance);
      const led = ON.db.ledgerRows(g.user.id);
      assert.ok(led.rows.some((x) => x.reason === 'refund' && x.delta === 15), '必须有 +15 的 refund 行，实际 ' + JSON.stringify(led.rows));
      assert.strictEqual(bypassRows(ON, g.user.id).length, 0, '开着时不得有放行留痕');
    } finally { ON.executor.failPlan = null; }
  });

  it('V50-A④ 预算护栏照旧：超 120% → 402 BUDGET_EXCEEDED 且置 paused', async () => {
    const g = await ON.newGuest();
    const { pid } = await mvProject(ON, g, { grant: 0 });
    ON.setMvProject(pid, { budget_credits: 60, credits_cost: 500, status: 'previewed' });
    const r = await ON.api('POST', '/v1/mv/projects/' + pid + '/jobs', { token: g.token, json: { type: 'preview' } });
    assert.strictEqual(r.status, 402, '开关开着时超预算必须仍 402，实际 ' + r.status + ' ' + r.text.slice(0, 200));
    assert.strictEqual(r.json && r.json.code, 'BUDGET_EXCEEDED', '错误码必须 BUDGET_EXCEEDED，实际 ' + JSON.stringify(r.json));
    const p = one(ON, 'SELECT paused,credits_cost FROM mv_projects WHERE id=?', pid);
    assert.strictEqual(p.paused, 1, '超预算必须照旧置 paused=1（S10），实际 ' + JSON.stringify(p));
  });

  it('V50-A⑤ 助手熔断开时照旧：fused 且会话置 broken，后续请求 409', async () => {
    const tok = await admin(ON);
    await setFlag(ON, tok, 'assistant_actions', true, 1);
    const g = await ON.newGuest();
    await tuneBalance(ON, g, 500);
    const workId = ON.seedWork(g.user.id);
    dbWrite(ON, "INSERT INTO chat_tickets(id,scope,subject_type,subject_id,user_id,action,args_json,est_credits,est_minutes,hash,ver,status,ttl_expire_at,created_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
      H.uniq('ct_'), 'assistant', 'user', g.user.id, g.user.id, 'music.regenerate', '{}', 500, 2, 'h', 'v', 'consumed', null, new Date().toISOString());
    const m1 = await ON.api('POST', '/v1/assistant/messages', {
      token: g.token, json: { client_msg_id: H.uniq('cm_'), text: '重新生成几个候选', context: { refs: [{ type: 'work', id: workId }] } },
    });
    assert.strictEqual(m1.status, 200, '熔断首触应是 200 带 fused（今天的行为），实际 ' + m1.status + ' ' + m1.text.slice(0, 200));
    assert.strictEqual(m1.json.meta && m1.json.meta.fused, true, 'meta.fused 必须为 true，实际 ' + JSON.stringify(m1.json.meta));
    assert.strictEqual(m1.json.ticket, undefined, '熔断时不得签出票');
    const sid = m1.json.session_id;
    assert.strictEqual((one(ON, 'SELECT status FROM chat_sessions WHERE id=?', sid) || {}).status, 'broken', '会话必须照旧置 broken');
    const m2 = await ON.api('POST', '/v1/assistant/messages', {
      token: g.token, json: { session_id: sid, client_msg_id: H.uniq('cm_'), text: '重新生成几个候选', context: { refs: [{ type: 'work', id: workId }] } },
    });
    assert.strictEqual(m2.status, 409, 'broken 会话后续请求必须仍 409，实际 ' + m2.status + ' ' + m2.text.slice(0, 160));
  });

  it('V50-A⑥ 开着时启动日志自证『积分校验=开』', async () => {
    assert.match(ON_BOOT_LOG, /\[credits\] 积分校验=开/, '启动日志必须显式打出当前是"开"（不许偷偷运行），日志快照：' + ON_BOOT_LOG.slice(-400));
  });

  // 与 V50-B⑨ 成对：同一前置（余额 50、报价 45）、同一动作，两侧唯一的差别就是"扣不扣"。
  // B⑨ 红 = 关着还在扣钱（2026-11-29 小米13 真机抓到的 45 积分事故）；这条红 = 开关把真扣改漂了。
  it('V50-A⑦ 余额充足照旧真扣（与 B⑨ 成对）：50→5、-45 落账、零留痕', async () => {
    const g = await ON.newGuest();
    await tuneBalance(ON, g, 50);
    const r = await ON.generate(g.token, { mode: 'simple', prompt: H.uniq('v50a7'), sec: 15, count: 3 });
    assert.strictEqual(r.status, 202, '余额够时必须 202，实际 ' + r.status + ' ' + r.text.slice(0, 200));
    assert.strictEqual(r.json.credits_charged, 45, 'credits_charged 照报 45，实际 ' + r.json.credits_charged);
    assert.strictEqual((await ON.credits(g.token)).balance, 5, '开着时余额必须真扣 50-45=5，实际 ' + (await ON.credits(g.token)).balance);
    const led = ON.db.ledgerRows(g.user.id);
    assert.ok(led.rows.some((x) => x.reason === 'gen' && x.delta === -45), '必须有 -45 的 gen 扣分账：' + JSON.stringify(led.rows));
    assert.strictEqual(bypassRows(ON, g.user.id).length, 0, '开着时一律不许有放行留痕：' + JSON.stringify(bypassRows(ON, g.user.id)));
  });
});

// ————————————————————————————— 关（缺省）：不拦，但账照记 —————————————————————————————
describe('V50-B 积分校验=关（缺省）· 一律放行 + 账照记 + 不退没扣过的钱', () => {
  before(async () => { OFF = await H.boot('V50B', { env: ENFORCED_OFF }); OFF_BOOT_LOG = OFF.log(); });
  after(async () => { if (OFF) await OFF.close(); });

  it('V50-B① 缺省即关：启动日志写明不校验，feature key 种子为关', async () => {
    assert.match(OFF_BOOT_LOG, /\[credits\] 积分校验=关/, '缺省状态必须在启动日志里一眼看见，日志快照：' + OFF_BOOT_LOG.slice(-500));
    const tok = await admin(OFF);
    const fl = await OFF.api('GET', '/admin/config/features', { token: tok });
    const kf = (fl.json.items || []).find((x) => x.key === 'creditsEnforced');
    assert.ok(kf, 'feature key creditsEnforced 必须存在于既有 feature_flags 机制里');
    assert.strictEqual(kf.enabled, false, '种子必须默认关（老板要求当前全部关闭积分验证），实际 ' + JSON.stringify(kf));
    const cfg = await OFF.api('GET', '/v1/app/config');
    assert.strictEqual(cfg.json.features.creditsEnforced, false, '/v1/app/config 必须把该 key 一起下发（端侧同一判据）');
  });

  it('V50-B② 生成：余额 0 照样 202，credits_cost/审计照记，不写扣分账也不欠负', async () => {
    const g = await OFF.newGuest();
    await tuneBalance(OFF, g, 0);
    const r = await OFF.generate(g.token, { mode: 'simple', prompt: H.uniq('v50b1'), sec: 15, count: 3 });
    assert.strictEqual(r.status, 202, '余额 0 也必须放行（不返回"积分不足"类错误），实际 ' + r.status + ' ' + r.text.slice(0, 200));
    assert.ok(r.json && r.json.job_id, '必须正常返回 job_id，实际 ' + r.text.slice(0, 200));
    assert.strictEqual(r.json.credits_charged, 45, '对外仍照实报"这一单记了 45"（账照记），实际 ' + r.json.credits_charged);
    const job = one(OFF, 'SELECT credits_cost,status FROM jobs WHERE id=?', r.json.job_id);
    assert.strictEqual(job.credits_cost, 45, 'jobs.credits_cost 必须照记 45（不许因开关清零/少记），实际 ' + JSON.stringify(job));
    const led = OFF.db.ledgerRows(g.user.id);
    assert.ok(!led.rows.some((x) => x.reason === 'gen' && x.delta === -45), '没扣的钱不许写进账本：' + JSON.stringify(led.rows));
    assert.strictEqual(sumDelta(led), (await OFF.credits(g.token)).balance, '放行不得破坏 Σdelta==balance');
    assert.ok((await OFF.credits(g.token)).balance >= 0, '余额不许被扣成负数（负余额在 ensureDaily 里永不结清）');
    const bp = bypassRows(OFF, g.user.id);
    assert.ok(bp.length >= 1, '必须留下"本来该拦、因开关放行"的记录', JSON.stringify(bp));
    const row = bp[bp.length - 1];
    assert.strictEqual(row.scope, 'charge', '扣费落点的留痕 scope 必须是 charge，实际 ' + row.scope);
    assert.strictEqual(row.cost, 45, '留痕要写清本应扣多少，实际 ' + row.cost);
    assert.strictEqual(row.balance, 0, '留痕要写清判定时余额，实际 ' + row.balance);
    assert.strictEqual(row.settled, 0, '未配对的留痕 settled 应为 0');
    assert.ok(/creditsEnforced|MB_CREDITS_ENFORCED/.test(row.enforced_by || ''), '留痕要写明是谁定的判据，实际 ' + row.enforced_by);
    const aud = auditBypassed(OFF);
    assert.ok(aud.length >= 1, 'audit 表必须能查到 credits_bypassed（不只 console）');
    const obj = JSON.parse(aud[aud.length - 1].obj);
    assert.strictEqual(obj.user_id, g.user.id, '审计行必须带 user_id，实际 ' + aud[aud.length - 1].obj);
    assert.strictEqual(obj.action, 'gen', '审计行必须带业务动作，实际 ' + aud[aud.length - 1].obj);
  });

  it('V50-B③ 试听+派单+开机：余额 0 一路 202，mv_projects.credits_cost 照记', async () => {
    const g = await OFF.newGuest();
    const { pid, ids } = await mvProject(OFF, g, { grant: 0 });
    await tuneBalance(OFF, g, 0);
    // 试听（每项目首次免费 → 再出一次才计费，正好压到 charge 落点）
    const pv1 = await OFF.api('POST', '/v1/mv/projects/' + pid + '/preview', { token: g.token, json: {} });
    assert.strictEqual(pv1.status, 202, '首次出样片应 202，实际 ' + pv1.status + ' ' + pv1.text.slice(0, 200));
    await OFF.waitForJob(g.token, pv1.json.job_id, { timeoutMs: 60000 });
    const pv2 = await OFF.api('POST', '/v1/mv/projects/' + pid + '/preview', { token: g.token, json: {} });
    assert.strictEqual(pv2.status, 202, '第二次出样片（要计费 5⚡）在余额 0 时也必须过，实际 ' + pv2.status + ' ' + pv2.text.slice(0, 200));
    assert.strictEqual(pv2.json.credits_charged, 5, '样片重出记账照旧 5，实际 ' + pv2.json.credits_charged);
    OFF.setMvProject(pid, { status: 'previewed' });
    // 派单（shoot 单镜，计费）
    const sh = await OFF.api('POST', '/v1/mv/projects/' + pid + '/jobs', { token: g.token, json: { type: 'shoot', params: { shot_id: ids[0] } } });
    assert.strictEqual(sh.status, 202, '余额 0 的计费派单必须过（不返回"积分不足"），实际 ' + sh.status + ' ' + sh.text.slice(0, 240));
    assert.ok(sh.json.credits_charged > 0, '派单记账照旧 >0，实际 ' + JSON.stringify(sh.json));
    // 开机（mv.boot 的报价总额硬顶是独立于 charge 的第二道余额闸）
    OFF.setMvProject(pid, { status: 'previewed', est_json: JSON.stringify({ credits: 5000 }), est_ver: 'v50estver' });
    const boot = await OFF.api('POST', '/v1/mv/projects/' + pid + '/boot', { token: g.token, json: { est_ver: 'v50estver' } });
    assert.strictEqual(boot.status, 202, '报价 5000⚡ 而余额 0，开机也必须放行（原 CREDITS_NOT_ENOUGH 落点），实际 ' + boot.status + ' ' + boot.text.slice(0, 240));
    // 预算护栏（超 120% 也不许拦、更不许置 paused —— 置了就等于"下一单还是拦"）
    OFF.setMvProject(pid, { budget_credits: 20, credits_cost: 5000, paused: 0, status: 'previewed' });
    const over = await OFF.api('POST', '/v1/mv/projects/' + pid + '/jobs', { token: g.token, json: { type: 'shoot', params: { shot_id: ids[1] } } });
    assert.strictEqual(over.status, 202, '超预算 120% 在开关关着时必须放行，实际 ' + over.status + ' ' + over.text.slice(0, 240));
    assert.strictEqual((one(OFF, 'SELECT paused FROM mv_projects WHERE id=?', pid) || {}).paused, 0, '关着时不得因预算置 paused=1');
    const p = one(OFF, 'SELECT credits_cost FROM mv_projects WHERE id=?', pid);
    assert.ok(p.credits_cost >= 5005, 'mv_projects.credits_cost 必须继续累加记账，实际 ' + JSON.stringify(p));
    const scopes = bypassRows(OFF, g.user.id).map((x) => x.scope);
    assert.ok(scopes.includes('charge'), '扣费落点留痕缺失：' + scopes.join(','));
    assert.ok(scopes.includes('mv.boot'), '开机余额闸必须留放行痕：' + scopes.join(','));
    assert.ok(scopes.includes('mv.budget'), '预算护栏必须留放行痕：' + scopes.join(','));
  });

  it('V50-B④ 出票：熔断阈值之上照样签票、会话不置 broken、confirm 真派单', async () => {
    const tok = await admin(OFF);
    await setFlag(OFF, tok, 'assistant_actions', true, 1);
    const g = await OFF.newGuest();
    const workId = OFF.seedWork(g.user.id);
    await tuneBalance(OFF, g, 0);
    dbWrite(OFF, "INSERT INTO chat_tickets(id,scope,subject_type,subject_id,user_id,action,args_json,est_credits,est_minutes,hash,ver,status,ttl_expire_at,created_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
      H.uniq('ct_'), 'assistant', 'user', g.user.id, g.user.id, 'music.regenerate', '{}', 500, 2, 'h', 'v', 'consumed', null, new Date().toISOString());
    const m1 = await OFF.api('POST', '/v1/assistant/messages', {
      token: g.token, json: { client_msg_id: H.uniq('cm_'), text: '重新生成几个候选', context: { refs: [{ type: 'work', id: workId }] } },
    });
    assert.strictEqual(m1.status, 200, '出票请求不得被熔断拒掉，实际 ' + m1.status + ' ' + m1.text.slice(0, 240));
    assert.strictEqual(m1.json.meta && m1.json.meta.fused, undefined, '关着时不许再报 fused，实际 ' + JSON.stringify(m1.json.meta));
    const t = m1.json.ticket;
    assert.ok(t && t.action === 'music.regenerate', '必须照样签出确认票（est_credits 照算照存），实际 ' + JSON.stringify(m1.json).slice(0, 240));
    assert.ok(t.est.credits > 0, '票面估价必须照算（只是不再当闸门），实际 ' + JSON.stringify(t.est));
    assert.strictEqual((one(OFF, 'SELECT status FROM chat_sessions WHERE id=?', m1.json.session_id) || {}).status, 'open', '关着时绝不把会话置 broken');
    assert.ok(bypassRows(OFF, g.user.id).some((x) => /fuse\./.test(x.scope || '')), '熔断放行也要留痕，实际 ' + JSON.stringify(bypassRows(OFF, g.user.id).map((x) => x.scope)));
    const cf = await OFF.api('POST', '/v1/assistant/tickets/' + t.ticket_id + '/confirm', { token: g.token, json: { ver: t.ver, hash: t.hash } });
    assert.strictEqual(cf.status, 200, '余额 0 也必须能确认执行（不弹"积分不足"），实际 ' + cf.status + ' ' + cf.text.slice(0, 240));
    assert.strictEqual(cf.json.ticket.status, 'succeeded', 'confirm 应 succeeded，实际 ' + JSON.stringify(cf.json).slice(0, 240));
    assert.ok(cf.json.credits_charged > 0, '记账照旧，实际 ' + cf.json.credits_charged);
    const job = one(OFF, 'SELECT credits_cost FROM jobs WHERE id=?', cf.json.job_id);
    assert.ok(job && job.credits_cost > 0, 'job.credits_cost 必须照记，实际 ' + JSON.stringify(job));
    assert.strictEqual((await OFF.credits(g.token)).balance, 0, '全程不得扣分、也不许扣成负数');
    const again = await OFF.api('POST', '/v1/assistant/messages', {
      token: g.token, json: { session_id: m1.json.session_id, client_msg_id: H.uniq('cm_'), text: '重新生成几个候选', context: { refs: [{ type: 'work', id: workId }] } },
    });
    assert.strictEqual(again.status, 200, '同一会话后续请求不得被 409 SESSION_BROKEN 挡（那是"关不干净"），实际 ' + again.status + ' ' + again.text.slice(0, 160));
  });

  it('V50-B⑤ 资损闸：放行后 job 失败，绝不退一笔从没扣过的钱', async () => {
    const g = await OFF.newGuest();
    await tuneBalance(OFF, g, 0);
    const stale = OFF.db.all("SELECT id FROM jobs WHERE type='music' AND status NOT IN ('done','failed','canceled')").map((x) => x.id);
    OFF.executor.planFail({ type: 'music', code: 'MOCK_ENGINE_ERROR', times: 3, message: 'V50 模拟失败', exclude: stale });
    try {
      const r = await OFF.generate(g.token, { mode: 'simple', prompt: H.uniq('v50b5'), sec: 15, count: 1 });
      assert.strictEqual(r.status, 202, '前置：余额 0 也要放行，实际 ' + r.status + ' ' + r.text.slice(0, 200));
      const bp = bypassRows(OFF, g.user.id).filter((x) => x.job_id === r.json.job_id);
      assert.strictEqual(bp.length, 1, '放行的那一笔必须已挂上 job 身份（失败退款认账靠它），实际 ' + JSON.stringify(bypassRows(OFF, g.user.id)));
      const job = await OFF.waitForJob(g.token, r.json.job_id, { timeoutMs: 60000 });
      assert.strictEqual(job.status, 'failed', '连败 3 次后应 failed，实际 ' + job.status);
      assert.strictEqual((await OFF.credits(g.token)).balance, 0,
        '这一单从没真扣过 → 失败退款必须被抑制，余额必须仍是 0（退了就是凭空造钱），实际 ' + (await OFF.credits(g.token)).balance);
      const led = OFF.db.ledgerRows(g.user.id);
      assert.ok(!led.rows.some((x) => x.reason === 'refund'), '账本里不许出现凭空 refund 行：' + JSON.stringify(led.rows));
      assert.strictEqual(one(OFF, 'SELECT settled FROM credit_bypass WHERE job_id=?', r.json.job_id).settled, 1, '留痕必须标记为已结清');
      assert.strictEqual(sumDelta(led), 0, 'Σdelta 必须仍等于 balance=0');
      assert.strictEqual(one(OFF, 'SELECT credits_cost FROM jobs WHERE id=?', r.json.job_id).credits_cost, 0, 'credits_cost 的 CAS 清零照做（收口不变）');
    } finally { OFF.executor.failPlan = null; }
  });

  it('V50-B⑥ 运营旋钮：不重启即可切回"拦"，再切回"放"', async () => {
    const g = await OFF.newGuest();
    await tuneBalance(OFF, g, 0);
    const tok = await admin(OFF);
    const on = await setFlag(OFF, tok, 'creditsEnforced', true, 1);
    assert.deepStrictEqual({ key: on.key, enabled: on.enabled, grayscale: on.grayscale }, { key: 'creditsEnforced', enabled: true, grayscale: 1 }, 'feature 应被写入既有 feature_flags');
    const blocked = await OFF.generate(g.token, { mode: 'simple', prompt: H.uniq('v50b6on'), sec: 15, count: 3 });
    assert.strictEqual(blocked.status, 400, '运营把 key 打开后必须立刻恢复拦截（灰度能力），实际 ' + blocked.status + ' ' + blocked.text.slice(0, 200));
    assert.strictEqual(blocked.json.code, 'CREDITS_NOT_ENOUGH', '实际 ' + blocked.text.slice(0, 160));
    const off = await setFlag(OFF, tok, 'creditsEnforced', false, 1);
    assert.strictEqual(off.enabled, false, '回退写回');
    const passed = await OFF.generate(g.token, { mode: 'simple', prompt: H.uniq('v50b6off'), sec: 15, count: 3 });
    assert.strictEqual(passed.status, 202, '再关掉必须又放行（可回退），实际 ' + passed.status + ' ' + passed.text.slice(0, 200));
    // 灰度：enabled=1 + gray=0 → 谁都不校验（关），证明沿用既有灰度语义而不是另造一套
    await setFlag(OFF, tok, 'creditsEnforced', true, 0);
    const grayOff = await OFF.generate(g.token, { mode: 'simple', prompt: H.uniq('v50b6gray'), sec: 15, count: 3 });
    assert.strictEqual(grayOff.status, 202, 'gray=0 时应无人被校验，实际 ' + grayOff.status + ' ' + grayOff.text.slice(0, 160));
    await setFlag(OFF, tok, 'creditsEnforced', false, 1); // 复位成缺省，别污染后面的用例
  });

  it('V50-B⑦ 对外契约形状不变：/v1/credits 照旧返回真值（只是不拿来拦）', async () => {
    const g = await OFF.newGuest();
    const c0 = await OFF.api('GET', '/v1/credits', { token: g.token });
    assert.strictEqual(c0.status, 200);
    for (const k of ['balance', 'daily_quota', 'daily_used', 'prices', 'items']) {
      assert.ok(Object.prototype.hasOwnProperty.call(c0.json, k), '/v1/credits 必须仍含 ' + k + '，实际 ' + Object.keys(c0.json).join(','));
    }
    assert.notStrictEqual(c0.json.balance, null, 'balance 不许被置成 null');
    for (const k of ['per_candidate', 'adjust', 'extend', 'cover', 'dsp']) {
      assert.ok(Object.prototype.hasOwnProperty.call(c0.json.prices, k), 'prices.' + k + ' 不许消失，实际 ' + JSON.stringify(c0.json.prices));
    }
    assert.ok(Array.isArray(c0.json.items), 'items 必须仍是数组');
    await tuneBalance(OFF, g, 0);
    const r = await OFF.generate(g.token, { mode: 'simple', prompt: H.uniq('v50b7'), sec: 15, count: 3 });
    assert.strictEqual(r.status, 202, '前置：放行', r.status + ' ' + r.text.slice(0, 160));
    const c1 = await OFF.api('GET', '/v1/credits', { token: g.token });
    assert.strictEqual(c1.json.balance, 0, '没扣的钱余额就该是 0（真值，不是被抹掉的假值）');
    assert.strictEqual(c1.json.daily_quota, 50, 'daily_quota 照旧来自运营定价');
    assert.ok((await OFF.me(g.token)).credits, '/v1/me 的 credits 段也照旧在');
  });

  it('V50-B⑧ 账本不变量：反复放行若干单后 Σdelta==balance 仍成立、无 invariant_violation', async () => {
    const g = await OFF.newGuest();
    await tuneBalance(OFF, g, 0);
    for (let i = 0; i < 3; i++) {
      const r = await OFF.generate(g.token, { mode: 'simple', prompt: H.uniq('v50b8-' + i), sec: 15, count: 4 });
      assert.strictEqual(r.status, 202, '第 ' + i + ' 单应放行，实际 ' + r.status + ' ' + r.text.slice(0, 160));
    }
    const bal = (await OFF.credits(g.token)).balance;
    const led = OFF.db.ledgerRows(g.user.id);
    assert.strictEqual(sumDelta(led), bal, '放行不得破坏账本不变量：Σ=' + sumDelta(led) + ' balance=' + bal);
    assert.ok(bal >= 0, '余额不许为负，实际 ' + bal);
    const bad = OFF.db.all("SELECT * FROM audit WHERE kind='credit.invariant_violation'");
    assert.strictEqual(bad.length, 0, '不得出现账本不变量破损告警：' + JSON.stringify(bad.map((x) => x.obj)));
    assert.ok(bypassRows(OFF, g.user.id).length >= 3, '每一笔被放行的都要能数出来');
  });

  // ——— 2026-11-29 真机取证补钉（小米13 · cl_3446ea57051cb6fc0260）———
  // B②/B⑧ 的前置都是**余额 0**，正好落在 `bal < cost` 那一支，闸门被问到了；
  // 而真机上游客 50→5 这一笔余额**够**，闸门零参与 → 45 被真扣。"余额够"这一支今天无人看守，
  // 所以这两条判词在修复前必须是红的（先证明抓得到 bug，再修）。
  it('V50-B⑨ 余额充足也不扣分：50 报价 45 → 走完仍 50、无 -45 行、留痕 1 行、credits_cost 照记 45', async () => {
    const g = await OFF.newGuest();
    await tuneBalance(OFF, g, 50);
    const before = (await OFF.credits(g.token)).balance;
    assert.strictEqual(before, 50, '前置：余额必须调到 50（报价 45 < 余额，故意走"余额够"那一支），实际 ' + before);
    const r = await OFF.generate(g.token, { mode: 'simple', prompt: H.uniq('v50b9'), sec: 15, count: 3 });
    assert.strictEqual(r.status, 202, '余额够时也必须放行，实际 ' + r.status + ' ' + r.text.slice(0, 200));
    const jobId = r.json && r.json.job_id;
    assert.ok(jobId, '必须返回 job_id，实际 ' + r.text.slice(0, 200));
    // ① 钱不许动：这一笔压根不该扣
    const after = (await OFF.credits(g.token)).balance;
    assert.strictEqual(after, 50, '开关关着 ⇒ 这一笔不扣：余额必须仍是 50（真机事故是 50→5），实际 ' + after);
    assert.strictEqual((await OFF.credits(g.token)).daily_used, 0, '"今日已用"必须仍是 0（没扣过的钱不许算已用），实际 ' + (await OFF.credits(g.token)).daily_used);
    // ② 账本里不许凭空多出这一笔扣分
    const led = OFF.db.ledgerRows(g.user.id);
    assert.ok(!led.error, '白盒读账本失败：' + led.error);
    assert.ok(!led.rows.some((x) => x.reason === 'gen' && x.delta === -45),
      '余额够也不许写 -45 的扣分账（真机事故就是这么来的）：' + JSON.stringify(led.rows));
    assert.strictEqual(sumDelta(led), 50, 'Σdelta 必须仍等于 balance=50，实际 Σ=' + sumDelta(led));
    // ③ 报价照记：不扣 ≠ 不记（以后开回来没法比对）
    assert.strictEqual(r.json.credits_charged, 45, '对外照实报"这一单记了 45"，实际 ' + JSON.stringify(r.json));
    const job = one(OFF, 'SELECT credits_cost,status FROM jobs WHERE id=?', jobId);
    assert.strictEqual(job.credits_cost, 45, 'jobs.credits_cost 必须照记报价 45（不许因开关少记/清零）：' + JSON.stringify(job));
    // ④ 逐条留痕：每一笔被放行的扣分都要数得出来，且当场就挂上 job 身份（失败退款认账靠它）
    const bp = bypassRows(OFF, g.user.id);
    assert.strictEqual(bp.length, 1, '余额够的那一笔同样必须落 credit_bypass 一行，实际 ' + JSON.stringify(bp));
    const row = bp[0];
    assert.strictEqual(row.scope, 'charge', 'scope 必须是 charge，实际 ' + row.scope);
    assert.strictEqual(row.cost, 45, '留痕要写清本应扣多少，实际 ' + row.cost);
    assert.strictEqual(row.balance, 50, '留痕要写清判定时余额（余额够也被放行这件事本身要留证），实际 ' + row.balance);
    assert.strictEqual(row.action, 'gen', '留痕要带业务动作，实际 ' + row.action);
    assert.strictEqual(row.ref_type, 'gen', '留痕要带退款配对坐标 ref_type，实际 ' + row.ref_type);
    assert.ok(/creditsEnforced|MB_CREDITS_ENFORCED/.test(row.enforced_by || ''), '留痕要写明判据来源，实际 ' + row.enforced_by);
    assert.strictEqual(row.job_id, jobId, '放行的那一笔必须当场挂上 job 身份（engine 失败退款认账靠它）：' + JSON.stringify(row));
    assert.strictEqual(row.settled, 0, 'job 还活着时 settled 必须为 0，实际 ' + row.settled);
  });

  it('V50-B⑩ 派单成功→job 失败（余额充足侧）：余额不动、不凭空 refund、settled=1', async () => {
    const g = await OFF.newGuest();
    await tuneBalance(OFF, g, 50);
    const stale = OFF.db.all("SELECT id FROM jobs WHERE type='music' AND status NOT IN ('done','failed','canceled')").map((x) => x.id);
    OFF.executor.planFail({ type: 'music', code: 'MOCK_ENGINE_ERROR', times: 3, message: 'V50 模拟失败（余额充足侧）', exclude: stale });
    try {
      const r = await OFF.generate(g.token, { mode: 'simple', prompt: H.uniq('v50b10'), sec: 15, count: 1 });
      assert.strictEqual(r.status, 202, '前置：余额 50 派单 15 必须放行，实际 ' + r.status + ' ' + r.text.slice(0, 200));
      const jobId = r.json.job_id;
      assert.strictEqual((await OFF.credits(g.token)).balance, 50, '前置：派单后余额仍 50（这一笔不该扣），实际 ' + (await OFF.credits(g.token)).balance);
      const bp = bypassRows(OFF, g.user.id).filter((x) => x.job_id === jobId);
      assert.strictEqual(bp.length, 1, '放行的那一笔必须已挂上 job 身份，否则失败退款认不到账（就是本次查出的连锁 bug）：'
        + JSON.stringify(bypassRows(OFF, g.user.id)));
      assert.strictEqual(one(OFF, 'SELECT credits_cost FROM jobs WHERE id=?', jobId).credits_cost, 15, '报价照记 15');
      const job = await OFF.waitForJob(g.token, jobId, { timeoutMs: 60000 });
      assert.strictEqual(job.status, 'failed', '连败 3 次后应 failed，实际 ' + job.status);
      const bal = (await OFF.credits(g.token)).balance;
      assert.strictEqual(bal, 50, '从没扣过的钱不许退回来：余额必须仍是 50（退了就成 65 = 凭空造钱），实际 ' + bal);
      const led = OFF.db.ledgerRows(g.user.id);
      assert.ok(!led.rows.some((x) => x.reason === 'refund'), '账本里不许出现凭空 refund 行：' + JSON.stringify(led.rows));
      assert.strictEqual(sumDelta(led), 50, 'Σdelta 必须仍等于 balance=50，实际 Σ=' + sumDelta(led));
      assert.strictEqual(one(OFF, 'SELECT settled FROM credit_bypass WHERE job_id=?', jobId).settled, 1, '留痕必须标记为已结清');
      assert.strictEqual(one(OFF, 'SELECT credits_cost FROM jobs WHERE id=?', jobId).credits_cost, 0, 'credits_cost 的 CAS 清零照做（收口不变）');
    } finally { OFF.executor.failPlan = null; }
  });

  // dsp 落点（works.js）的补偿退款与扣分**不在同一坐标**（charge 写 (work, w.id)，refund 写 (dsp, 'work')），
  // 所以 CG.takeRefundSuppression 的按坐标认账在这里天然认不出来 —— 开关一关，"幂等命中 → 退款"就凭空造钱。
  // 修复前 charge 只在余额不足时放行，这条洞只咬穷人；本次改动把放行面扩到所有人，必须一起堵上。
  it('V50-B⑪ dsp 幂等命中：没扣过的钱不许退（余额必须纹丝不动）', async () => {
    const g = await OFF.newGuest();
    await tuneBalance(OFF, g, 50);
    const workId = OFF.seedWork(g.user.id);
    dbWrite(OFF, 'UPDATE works SET audio_master=? WHERE id=?', '2026-11/v50_master.wav', workId);
    const body = { op: 'trim', params: { start: 0, end: 5 } };
    const d1 = await OFF.api('POST', '/v1/works/' + workId + '/dsp', { token: g.token, json: body });
    assert.strictEqual(d1.status, 202, '前置：首次 dsp 必须 202，实际 ' + d1.status + ' ' + d1.text.slice(0, 240));
    const d2 = await OFF.api('POST', '/v1/works/' + workId + '/dsp', { token: g.token, json: body });
    assert.strictEqual(d2.status, 202, '幂等重放也必须 202（同一 job），实际 ' + d2.status + ' ' + d2.text.slice(0, 240));
    assert.strictEqual(d2.json.job_id, d1.json.job_id, '第二次必须命中同一个 job（幂等），实际 ' + d1.json.job_id + ' vs ' + d2.json.job_id);
    const bal = (await OFF.credits(g.token)).balance;
    assert.strictEqual(bal, 50, 'dsp 那一笔从没真扣 → 幂等命中的补偿退款必须整条跳过（退了就是 55 = 凭空造钱），实际 ' + bal);
    const led = OFF.db.ledgerRows(g.user.id);
    assert.ok(!led.rows.some((x) => x.reason === 'refund'), '账本里不许出现凭空 refund 行：' + JSON.stringify(led.rows));
    assert.strictEqual(sumDelta(led), 50, 'Σdelta 必须仍等于 balance=50，实际 Σ=' + sumDelta(led));
  });
});
