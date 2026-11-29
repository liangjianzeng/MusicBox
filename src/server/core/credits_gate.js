// 积分总开关：全服务端「因积分不足而拦」的**唯一判据出口**（2026-11-29）
//
// 为什么要有这个文件：积分闸门原先散在 6 个文件 9 处（charge 的余额校验、mv.boot 报价总额硬顶、
// 项目预算护栏、mv/assistant/music 三条助手熔断、以及围绕它们的派单前置）。任何一处漏改就是
// 「关不干净」，而各自发明一份「怎么算关」就是「开不回来」。所有落点现在只问这里，判据只有一份。
//
// 两态语义（老板 2026-11-29 定）：
//   · 开：每个落点照今天一样拦 —— 落点处 `bypass()` 返回 null 即走原代码路径，一个字节都不漂
//     （回退保证，验收用 MB_CREDITS_ENFORCED=1 跑既有用例钉死）。
//   · 关（当前默认）：不再因积分不足拦任何业务 —— 出票/派单/生成/试听/DSP 一律放行。
//     **但账照记**：`credits_cost`（mv_projects / jobs）、`est_credits`、用量指标、审计行一律照写，
//     退款逻辑与账本表结构一个都不碰。唯一的例外是「本来会被拦的那一笔」不再写扣分账：
//     余额 0 却照样扣成负数，事后 refund 就会凭空造出钱来（资损），而且负余额在 ensureDaily 里
//     永不结清（它只 expire>0 的余额），开关一旦开回来这些人会被永久锁死 —— 所以那笔不扣，
//     改由 credit_bypass 表留痕，并在配对退款处按这条留痕抑制（见 credits.refund / engine.requeueOrFail）。
//
// 两个旋钮（都能用，优先级从高到低）：
//   1) 环境变量总闸 `MB_CREDITS_ENFORCED=1|0`：硬闸，运营在后台改不动；缺省不设 = 交给第 2 个旋钮。
//   2) 运营 feature key `creditsEnforced`：沿用既有 feature_flags 机制（/admin/config/features 改、
//      /v1/app/config 下发、支持 grayscale 按用户灰度），种子默认 enabled=0 = 关。
'use strict';
const config = require('../config');
const store = require('./store');
const U = require('./util');
const AC = require('./appconfig');

const FLAG_KEY = 'creditsEnforced';
const AUDIT_KIND = 'credits_bypassed';

// 环境变量三态：未设/空串 → null（不表态，交给 feature key）；1|true|on|yes → true；0|false|off|no → false。
// 认不出的值按「不表态」走并在判据里带出来，让人从启动日志看见写错了，而不是悄悄按某种默认跑。
function envPin() {
  const raw = process.env.MB_CREDITS_ENFORCED;
  if (raw === undefined || raw === null || String(raw).trim() === '') return { pin: null, raw: null };
  const v = String(raw).trim().toLowerCase();
  if (['1', 'true', 'on', 'yes'].includes(v)) return { pin: true, raw: String(raw) };
  if (['0', 'false', 'off', 'no'].includes(v)) return { pin: false, raw: String(raw) };
  return { pin: null, raw: String(raw), bogus: true };
}

// 唯一判据：此刻这个用户的积分闸门是否生效。开关开着 → 各落点照今天拦；关着 → 各落点调 bypass() 放行。
// userId 只影响 feature key 的灰度桶（grayscale<1 时按用户哈希分桶），env 硬闸与身份无关。
function creditsEnforced(userId) {
  const e = envPin();
  if (e.pin === true) return true;
  if (e.pin === false) return false;
  return AC.featureOn(FLAG_KEY, userId == null ? null : String(userId));
}

// 给启动日志 / 留痕 / 运营看板用：此刻（这个用户）的状态 + 是谁定的 —— 不猜，直接说判据来源。
// partial：灰度中（一部分人拦、一部分人放），启动日志必须能看出这种"半开"状态，不许报成整开/整关。
function state(userId) {
  const e = envPin();
  if (e.pin === true) return { enforced: true, partial: false, gray: 1, source: 'env:MB_CREDITS_ENFORCED=' + e.raw };
  if (e.pin === false) return { enforced: false, partial: false, gray: 0, source: 'env:MB_CREDITS_ENFORCED=' + e.raw };
  const f = AC.flag(FLAG_KEY);
  const src = (e.bogus ? 'env:MB_CREDITS_ENFORCED 值不合法「' + e.raw + '」已忽略 → ' : '') + 'feature:' + FLAG_KEY;
  return {
    enforced: AC.featureOn(FLAG_KEY, userId == null ? null : String(userId)),
    partial: !!f.enabled && f.grayscale > 0 && f.grayscale < 1,
    gray: f.grayscale,
    source: src + '=' + (f.enabled ? 'on' : 'off') + '（gray ' + f.grayscale + '）',
  };
}

// 落点调用：此刻「若开关开着，这一笔本应被拦」。
// 返回 bypass 行 id（真值）= 开关关着，调用方**必须放行**；返回 null = 开关开着，调用方照今天拦。
// 放行事实两头留痕：credit_bypass 表（可查、可与退款配对）+ audit(kind=credits_bypassed)。
// 留痕写不进（老库未迁移/只读）也绝不阻断业务 —— 这是「不拦」开关，不是「不许干活」开关。
function bypass(info) {
  const o = info || {};
  const userId = o.userId == null ? null : String(o.userId);
  if (creditsEnforced(userId)) return null;
  const st = state(userId);
  const cost = Math.max(0, Math.trunc(Number(o.cost) || 0));
  const balance = o.balance == null ? null : Math.trunc(Number(o.balance));
  const id = U.uid('cb_');
  const now = U.nowIso();
  const detail = o.detail == null ? null : U.jstr(o.detail);
  try {
    store.run(
      'INSERT INTO credit_bypass(id,user_id,scope,action,ref_type,ref_id,job_id,cost,balance,enforced_by,detail,settled,created_at) '
      + 'VALUES(?,?,?,?,?,?,?,?,?,?,?,0,?)',
      id, userId, String(o.scope || ''), o.action == null ? null : String(o.action),
      o.refType == null ? null : String(o.refType), o.refId == null ? null : String(o.refId),
      o.jobId == null ? null : String(o.jobId), cost, balance, st.source, detail, now);
  } catch (e) { /* 表缺失（老库演练库）不阻断：下面 audit 仍有痕 */ }
  store.log(AUDIT_KIND, {
    bypass_id: id, scope: String(o.scope || ''), user_id: userId, action: o.action == null ? null : String(o.action),
    ref_type: o.refType == null ? null : String(o.refType), ref_id: o.refId == null ? null : String(o.refId),
    job_id: o.jobId == null ? null : String(o.jobId), cost, balance, enforced: false, enforced_by: st.source,
    detail: o.detail == null ? undefined : o.detail,
  });
  return id;
}

// 扣费被放行的那一笔后来生成了 job：把 job 身份补到留痕上。
// 为什么需要：job 最终失败时 engine 会按 jobs.credits_cost 自动退款（契约 §4），而那笔钱从没真扣过，
// 不认账就会凭空造钱。认账靠的就是这条 job_id。
function linkJob(bypassId, jobId) {
  if (!bypassId || !jobId) return false;
  try {
    store.run('UPDATE credit_bypass SET job_id=? WHERE id=?', String(jobId), String(bypassId));
    return true;
  } catch (e) { return false; }
}

// 放行的那一笔最终**没生出 job**（enqueue 撞幂等 / 派单前放弃）：把这条留痕就地结清。
// 为什么必须结清：留痕是"这一笔没扣过、别退它"的凭证。一条挂着 job_id=null 的活凭证既不等于已派单，
// 也不等于已闭环 —— 调用方此时若再按坐标发一次补偿退款，takeRefundSuppression 的模糊匹配会去抓
// **同坐标最早那条**留痕结清（很可能是另一个还活着的 job 的凭证），于是那个 job 日后失败时按 job_id
// 认不到账 → 照退 → 凭空造钱。按 id 精确结清，不做坐标匹配。
// 只动 settled 位 + 审计，绝不碰 credit_ledger；开关开着时调用方根本拿不到 bypassId，走不到这里。
function release(bypassId, detail) {
  if (!bypassId) return false;
  try {
    const row = store.get('SELECT id,user_id,scope,ref_type,ref_id,cost FROM credit_bypass WHERE id=? AND settled=0', String(bypassId));
    if (!row) return false;
    store.run('UPDATE credit_bypass SET settled=1 WHERE id=?', String(bypassId));
    store.log(AUDIT_KIND, {
      bypass_id: row.id, scope: 'released', user_id: row.user_id, ref_type: row.ref_type, ref_id: row.ref_id,
      cost: row.cost, reason: '放行的那一笔没有生出 job（幂等命中/派单放弃）：从未扣分 ⇒ 补偿退款整条跳过，留痕就地结清',
      detail: detail == null ? undefined : detail,
    });
    return true;
  } catch (e) { return false; }
}

// 配对退款抑制：调用方（credits.refund）准备退款前先问一句「这笔钱当初是真扣的吗」。
// 命中 → 标记该留痕已结清并返回 true（调用方**必须跳过**账本写入，否则会凭空造钱）。
// 只在开关关着时才可能被调用到；开关开着时 refund 的行为与今天逐字节一致。
function takeRefundSuppression(o) {
  const x = o || {};
  const userId = x.userId == null ? null : String(x.userId);
  if (creditsEnforced(userId)) return false;
  const amt = Math.max(0, Math.trunc(Number(x.cost) || 0));
  if (!amt) return false;
  const refIds = [x.refId, x.onceId].filter((v) => v != null && String(v) !== '').map(String);
  if (!refIds.length) return false;
  try {
    const ph = refIds.map(() => '?').join(',');
    // 先确认这个坐标上**没有还没退过的真扣分**：有，就说明这趟退款是真实的，必须照做（否则用户亏钱）。
    // 只有真扣分都已退平、却还剩着放行留痕时，这一笔才是"退一笔从没扣过的钱"。
    const ded = store.get(
      'SELECT COUNT(*) AS n FROM credit_ledger WHERE user_id=? AND ref_type IS ? AND ref_id IN (' + ph + ') AND delta=?',
      userId, x.refType == null ? null : String(x.refType), ...refIds, -amt);
    const ret = store.get(
      "SELECT COUNT(*) AS n FROM credit_ledger WHERE user_id=? AND reason='refund' AND ref_type IS ? AND ref_id IN (" + ph + ') AND delta=?',
      userId, x.refType == null ? null : String(x.refType), ...refIds, amt);
    if (((ded && ded.n) || 0) > ((ret && ret.n) || 0)) return false;
    const row = store.get(
      'SELECT id FROM credit_bypass WHERE settled=0 AND user_id IS ? AND ref_type IS ? AND ref_id IN (' + ph + ') AND cost=? '
      + 'ORDER BY rowid ASC LIMIT 1',
      userId, x.refType == null ? null : String(x.refType), ...refIds, amt);
    if (!row) return false;
    store.run('UPDATE credit_bypass SET settled=1 WHERE id=?', row.id);
    store.log(AUDIT_KIND, {
      bypass_id: row.id, scope: 'refund_suppressed', user_id: userId, action: x.action == null ? null : String(x.action),
      ref_type: x.refType == null ? null : String(x.refType), ref_id: refIds[0], cost: amt,
      reason: '当初那一笔未真实扣分（开关放行），退款照做即为凭空造钱 —— 已抑制',
    });
    return true;
  } catch (e) { return false; }
}

// 同上，按 job 身份认账（engine 的失败自动退款路径只有 job_id 可依据）。
function takeRefundSuppressionByJob(jobId, userId) {
  if (!jobId) return false;
  if (creditsEnforced(userId == null ? null : String(userId))) return false;
  try {
    const row = store.get('SELECT id FROM credit_bypass WHERE settled=0 AND job_id=? ORDER BY rowid ASC LIMIT 1', String(jobId));
    if (!row) return false;
    store.run('UPDATE credit_bypass SET settled=1 WHERE id=?', row.id);
    store.log(AUDIT_KIND, {
      bypass_id: row.id, scope: 'refund_suppressed', user_id: userId == null ? null : String(userId),
      job_id: String(jobId), reason: '该 job 的扣分当初被开关放行，失败退款照做即为凭空造钱 —— 已抑制',
    });
    return true;
  } catch (e) { return false; }
}

module.exports = {
  FLAG_KEY, AUDIT_KIND,
  envPin, creditsEnforced, state,
  bypass, linkJob, release, takeRefundSuppression, takeRefundSuppressionByJob,
};
