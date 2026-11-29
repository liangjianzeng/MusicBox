// V51 · 同 work 续作不许变死胡同；角色名不许当画面描述烧进定妆照（2026-11-29 真机抓到）
//
// 现场一（小米13）：同一首歌再点「新 MV」→ 选曲 → 确认主演，屏幕上只剩红条
// 「该作品已有进行中的 MV 项目，请先取消或完成它」，而这一屏既没有"取消"也没有"进入已有
// 项目"的入口 —— 用户当场卡死。可 MV 本就是"一个作品一个在制片项"（mv.js:168 的 dup 检查），
// 那这时候正确的语义是**把已有项目还给你继续**，不是抛错把人关在门外。
//
// 现场二（同一台机器，两轮都复现）：定妆照左上角被烧进「中选 · 候选1」这种文字。根因是
// App 把歌名塞成 character.name（mv_state.dart:311），服务端又把 [brief, ch.name] 拼成
// 画面提示词 —— 名字是身份，不是长相，模型只能把它当字幕画出来。
//
// 纪律：跑真 HTTP 端点 + 真 jobs.payload（mock-only，Comfy/LLM 由 helpers 指不可达），
// 断言打在响应码、库里的行数、以及**真的写进 jobs.payload 的那段 desc** 上。
'use strict';
const { describe, it, before, after } = require('node:test');
const assert = require('node:assert');
const H = require('./helpers.js');

let S;
before(async () => { S = await H.boot('V51'); });
after(async () => { await S.close(); });

async function mkProject(ctx, g, opts) {
  opts = opts || {};
  const workId = ctx.seedWork(g.user.id, { lyrics: opts.lyrics === undefined ? '' : opts.lyrics });
  const r = await ctx.api('POST', '/v1/mv/projects', {
    token: g.token,
    json: {
      work_id: workId,
      brief: opts.brief || '',
      character: Object.assign({ gender: 'f', source: 'ai' }, opts.character || {}),
    },
  });
  assert.strictEqual(r.status, 201, '前置建项目应 201，实际 ' + r.status + ' ' + r.text.slice(0, 200));
  return { workId, project: r.json.project };
}

describe('V51 · 续作与定妆照画面描述', () => {
  it('V51-① 同 work 再次建项目必须把已有项目还给我（200 + 同一个 id），不再 409 关门', async () => {
    const g = await S.newGuest();
    const { workId, project } = await mkProject(S, g, { brief: '微醺夜色' });
    const again = await S.api('POST', '/v1/mv/projects', {
      token: g.token,
      json: { work_id: workId, brief: '微醺夜色', character: { gender: 'f', source: 'ai' }, resume: true },
    });
    assert.strictEqual(again.status, 200, '续作应 200，实际 ' + again.status + ' ' + again.text.slice(0, 220));
    assert.ok(again.json && again.json.project, '响应必须带 project，App 才能跳回定妆步：' + again.text.slice(0, 200));
    assert.strictEqual(again.json.project.id, project.id,
      '必须还给同一个项目，另起一个＝把用户已有的定妆照与剧本丢在原地');
    assert.strictEqual(again.json.existing, true,
      '要能区分"新建"与"续作"，App 据此决定要不要再烧一次定妆算力');
  });

  it('V51-①b 不带 resume 必须照旧 409 —— 契约另一侧不许被我悄悄放宽（V13-⑩ 钉过幂等）', async () => {
    const g = await S.newGuest();
    const { workId } = await mkProject(S, g);
    const r = await S.api('POST', '/v1/mv/projects', {
      token: g.token, json: { work_id: workId, character: { gender: 'f', source: 'ai' } },
    });
    assert.strictEqual(r.status, 409, '不显式续作就该 409，实际 ' + r.status + ' ' + r.text.slice(0, 180));
  });

  it('V51-② 续作不许在库里多插一行项目或角色（幂等，不是"再建一个"）', async () => {
    const g = await S.newGuest();
    const { workId } = await mkProject(S, g);
    for (let i = 0; i < 3; i++) {
      await S.api('POST', '/v1/mv/projects', {
        token: g.token, json: { work_id: workId, character: { gender: 'f', source: 'ai' }, resume: true },
      });
    }
    const rows = S.db.all('SELECT id FROM mv_projects WHERE work_id=?', workId);
    assert.strictEqual(rows.length, 1, '同 work 反复进入向导竟有 ' + rows.length + ' 个项目：白烧预算与算力');
    const chs = S.db.all(
      'SELECT c.id FROM mv_characters c JOIN mv_projects p ON p.id=c.project_id WHERE p.work_id=?', workId);
    assert.strictEqual(chs.length, 1, '角色也必须只有一个（N1 单主演）');
  });

  it('V51-③ 别人的同 work 休想"续"走（作品不属于你仍是 NOT_FOUND，不泄露项目）', async () => {
    const owner = await S.newGuest();
    const thief = await S.newGuest();
    const { workId } = await mkProject(S, owner);
    // 连 resume 也带上：越权面必须在"我想续作"这条最宽松的路径上也不漏水
    const r = await S.api('POST', '/v1/mv/projects', {
      token: thief.token, json: { work_id: workId, character: { gender: 'f', source: 'ai' }, resume: true },
    });
    assert.strictEqual(r.status, 404, '别人的作品必须 404，实际 ' + r.status + ' ' + r.text.slice(0, 160));
    assert.ok(!r.json || !r.json.project, '不许把别人的项目形状吐出去');
  });

  it('V51-④ 已取消/已失败的项目不算占用，必须还能 201 新建（防我把口子改宽过头）', async () => {
    const g = await S.newGuest();
    const { workId, project } = await mkProject(S, g);
    S.db.all('SELECT 1'); // 预热
    const w = H.openWhiteDb(S.dbPath);
    try { w.prepare("UPDATE mv_projects SET status='canceled' WHERE id=?").run(project.id); }
    finally { try { w.close(); } catch (e) { /* noop */ } }
    const r = await S.api('POST', '/v1/mv/projects', {
      token: g.token, json: { work_id: workId, character: { gender: 'f', source: 'ai' } },
    });
    assert.strictEqual(r.status, 201, '前一个已取消，就该让我开新的，实际 ' + r.status + ' ' + r.text.slice(0, 200));
    assert.notStrictEqual(r.json.project.id, project.id, '必须是真的另起新项，不是把 canceled 那个翻回来');
  });

  it('V51-⑤ 定妆照的画面描述里不许出现角色名（名字不是长相），但 brief 必须在', async () => {
    const g = await S.newGuest();
    const title = '中性 · 候选1'; // 真机 App 就是把歌名塞成 character.name 的
    const { project } = await mkProject(S, g, { brief: '微醺夜色里的对唱', character: { name: title } });
    const j = await S.api('POST', '/v1/mv/projects/' + project.id + '/jobs', {
      token: g.token, json: { type: 'cast_image' },
    });
    assert.ok(j.status === 202 || j.status === 200, '前置：派发定妆任务应被受理，实际 ' + j.status + ' ' + j.text.slice(0, 200));
    const row = S.db.all('SELECT payload FROM jobs WHERE id=?', j.json.job_id)[0];
    assert.ok(row, '前置：任务必须入库');
    const p = JSON.parse(row.payload);
    const desc = String(p.desc || '');
    assert.ok(!desc.includes(title),
      '角色名「' + title + '」又被当画面描述送进引擎了 —— 模型会把它当字幕烧进定妆照：desc=' + desc);
    assert.ok(!/候选/.test(desc), 'desc 里残留"候选"字样＝标题类文案混进了画面描述：' + desc);
    assert.ok(desc.includes('微醺'), '用户写的一句话创意必须进画面描述，否则定妆照和用户说的毫无关系：' + desc);
  });
});
