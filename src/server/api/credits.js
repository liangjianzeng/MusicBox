// 积分：每日免费 50 惰性重置（daily_expire+daily_free 成对入账）、扣分/退款原语、/v1/credits（2026-11-23）
'use strict';
const config = require('../config');
const store = require('../core/store');
const bus = require('../core/bus');
const U = require('../core/util');
const AC = require('../core/appconfig');
const CG = require('../core/credits_gate');

// 定价走运营配置中心（后台可改、热生效）；config.js 值仅作首次种子默认
function COST() { return AC.credits(); }

// 新自然日首次触碰：balance>0 记 daily_expire，再 +daily_free 记 daily_free（账本链不变量由 appendLedger 保证）
function ensureDaily(userId) {
  const today = U.todayLocal();
  const last = store.getPref(userId, 'credit_reset_day');
  if (last === today) return;
  store.tx(() => {
    // 事务内二次确认（防并发）
    if (store.getPref(userId, 'credit_reset_day') === today) return;
    const bal = store.getBalance(userId);
    let after = bal;
    if (bal > 0) after = store.appendLedger(userId, -bal, 'daily_expire', 'day', today);
    after = store.appendLedger(userId, COST().daily_free, 'daily_free', 'day', today);
    store.setPref(userId, 'credit_reset_day', today);
    store.onCommit(() => bus.creditDelta(userId, after - bal, after)); // 提交后再推（outbox）
  });
  store.log('credit.daily_reset', { user_id: userId, day: today });
}

// 扣分（先扣分后派单）；余额不足抛 CREDITS_NOT_ENOUGH
// 积分总开关（core/credits_gate.js 唯一判据）关时：这里放行，且**不写扣分账**。
// 为什么不写成负余额：① 后续 refund 是按 cost 退的，没扣过的钱照退 = 凭空造钱（资损）；
// ② ensureDaily 只结清 >0 的余额，负余额永远留在账上，开关开回来时这些人被永久锁死。
// 放行事实由 gate 落 credit_bypass 表 + audit(credits_bypassed)，与上面的退款抑制一一配对。
//
// 2026-11-29 修（小米13 真机取证 cl_3446ea57051cb6fc0260）：闸门必须**每一笔都问**，与余额够不够无关。
// 旧写法是 `bal < cost ? CG.bypass(...) : null` —— 只在余额不足那一支问一次，于是余额够的人直接
// 落到 appendLedger 真扣，开关等于只管"别给穷报错"，没做到"这一笔不该扣"：开关关着时游客 50→5 被真扣 45。
// 而且那条支路没有 bypass 行 ⇒ works.js 的 linkJob 不发生 ⇒ engine 的失败退款认不到账（失败即凭空造钱）。
// 现在：判据仍然只有一份（CG.bypass 内部问 creditsEnforced，开着时恒回 null ⇒ 下面整段与今天逐字节一致）。
function charge(userId, cost, reason, refType, refId) {
  cost = Math.max(0, Math.trunc(Number(cost) || 0));
  if (cost === 0) return { ok: true, balance_after: store.getBalance(userId), charged: false };
  if (!U.allowRate('credit:' + userId, 60, 60000)) throw new U.ApiError('RATE_LIMITED', '操作过于频繁，请稍后再试');
  ensureDaily(userId);
  return store.tx(() => {
    const bal = store.getBalance(userId);
    const bypassId = CG.bypass({ scope: 'charge', userId, action: reason, cost, balance: bal, refType, refId });
    if (bypassId) return { ok: true, balance_after: bal, charged: false, bypassed: true, bypass_id: bypassId };
    if (bal < cost) throw new U.ApiError('CREDITS_NOT_ENOUGH', `积分不足，本次需要 ${cost} 积分，当前余额 ${bal}`);
    const after = store.appendLedger(userId, -cost, reason, refType, refId);
    store.onCommit(() => bus.creditDelta(userId, -cost, after)); // COMMIT 之后才推余额，崩溃不会留下"已扣款"幻影
    return { ok: true, balance_after: after, charged: true };
  });
}

// 退款（失败自动全额退回；幂等由调用方保证只调一次）
function refund(userId, cost, refType, refId, opts) {
  cost = Math.max(0, Math.trunc(Number(cost) || 0));
  if (!cost) return { ok: true, balance_after: store.getBalance(userId) };
  // opts.once = 唯一事件 id（如 job_id）时启用查重：同一事件的退款被两条通道（cancel / job fail）各发一次时，
  // 后到者不再入账。注意：**不能**拿 refType+refId 当默认查重键 —— 同一项目/同一 kind 的多次合法退款
  // 会被误吞，那是用户亏钱。查重只在事件本身唯一时启用。
  const onceId = opts && opts.once ? String(opts.once) : null;
  // 开关关着时：当初那一笔若被放行（没真扣），这次退款必须跳过账本 —— 否则就是凭空造钱。
  // 开关开着时 takeRefundSuppression 恒 false，下面整段与今天逐字节一致。
  if (CG.takeRefundSuppression({ userId, cost, refType, refId, onceId, action: 'refund' })) {
    return { ok: true, bypassed: true, balance_after: store.getBalance(userId) };
  }
  const out = store.tx(() => {
    if (onceId && store.hasLedgerEntry(userId, 'refund', refType, onceId)) {
      return { ok: true, deduped: true, balance_after: store.getBalance(userId) };
    }
    const after = store.appendLedger(userId, cost, 'refund', refType, onceId || refId);
    store.onCommit(() => bus.creditDelta(userId, cost, after));
    return { ok: true, balance_after: after };
  });
  return out;
}

function summary(userId) {
  ensureDaily(userId);
  const balance = store.getBalance(userId);
  const used = store.get(
    `SELECT COALESCE(SUM(CASE WHEN delta<0 AND reason<>'daily_expire' THEN -delta
                              WHEN reason='refund' THEN -delta ELSE 0 END),0) AS used
     FROM credit_ledger
     WHERE user_id=? AND rowid > COALESCE((SELECT rowid FROM credit_ledger WHERE user_id=? AND reason='daily_free' ORDER BY rowid DESC LIMIT 1),0)`,
    userId, userId);
  return { balance, daily_quota: COST().daily_free, daily_used: Math.max(0, (used && used.used) || 0) };
}

// GET /v1/credits → {balance, daily_quota, daily_used, prices, items}
// prices 必须来自 COST()（运营配置中心，热改）——**不能**用 config.js 的默认值：
// 端侧的扣费闸门与价格展示都吃这个字段，给一个"看起来对"的默认值 = 运营一改价，
// 界面就拿着旧价格放行用户，然后在派单处被服务端拒绝（界面说了不算）。
function prices() {
  const c = COST();
  return {
    per_candidate: c.per_candidate,
    adjust: c.adjust,
    extend: c.extend,
    cover: c.cover,
    dsp: c.dsp,
  };
}

function getCredits(ctx) {
  const user = ctx.requireUser();
  const s = summary(user.id);
  const items = store.all(
    'SELECT delta,reason,balance_after,ref_type,ref_id,created_at FROM credit_ledger WHERE user_id=? ORDER BY rowid DESC LIMIT 50', user.id)
    .map(r => ({ delta: r.delta, reason: r.reason, balance_after: r.balance_after, ref_type: r.ref_type, ref_id: r.ref_id, created_at: r.created_at }));
  return { status: 200, body: { ...s, prices: prices(), items } };
}

module.exports = { ensureDaily, charge, refund, summary, prices, routes: [{ m: 'GET', p: '/v1/credits', h: getCredits }] };
