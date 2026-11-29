'use strict';
// V49 · 主演性别必须真的进到定妆照的生成提示词里（2026-11-29 真机实测抓到）
//
// 实测：小米13 上选「主演性别=女」+ AI 生成歌手通道，App 把 payload.gender='f' 正确发给
// 了任务（DB 里 jobs.payload.gender=="f" 可查），但出来的 3 张定妆照是三个成年男人。
// 根因在 executor：`desc = p.desc || (gender 兜底)` —— desc 非空时性别被整条吞掉，
// 而实测 desc 传进来的是**作品标题**「中性 · 候选1」，既不是长相也不含性别。
// 发起人明确要求过：性别是硬事实，不许当风格点缀。所以这里按"性别权威"定死：
// gender 决定人的人性别人称词，desc 只能补充与性别无关的细节；desc 里若带着相反
// 性别词，一律剥掉，不许把模型带偏。
//
// 判词纪律（§6.3）：这是纯函数决策点，断言打在**实际送去引擎的字符串**上；
// 破坏验证：把 castPromptDesc 换回 `p.desc || 兜底` 的原写法，①③⑥ 即红。
const { describe, it } = require('node:test');
const assert = require('node:assert');
const mv = require('../../src/executor/lanes/mv.js');

const FEMALE = /\byoung woman\b|\bfemale\b|\bwoman\b/i;
const MALE = /\byoung man\b|\bmale\b|\bman\b/i;

describe('V49 · 定妆照提示词里的性别是真事实', () => {
  it('V49-① 选女演员时提示词必须写女性，哪怕 desc 是歌名', () => {
    const s = mv.castPromptDesc({ gender: 'f', desc: '中性 · 候选1' });
    assert.match(s, FEMALE, '女主演却不含女性称谓＝引擎只能瞎猜（实测猜成了男人）：' + s);
    assert.doesNotMatch(s, MALE, '同一条提示词里不许混进男性称谓：' + s);
  });

  it('V49-② 选男演员时提示词必须写男性', () => {
    const s = mv.castPromptDesc({ gender: 'm', desc: '中性 · 候选1' });
    assert.match(s, MALE, '男主演却不含男性称谓：' + s);
    assert.doesNotMatch(s, FEMALE, '同一条提示词里不许混进女性称谓：' + s);
  });

  it('V49-③ desc 带着相反性别时，gender 必须赢（不许被文案带偏）', () => {
    const s = mv.castPromptDesc({ gender: 'f', desc: 'a young man in red shirt, 微醺' });
    assert.match(s, FEMALE, '性别是用户选的，desc 不能翻案：' + s);
    assert.doesNotMatch(s, MALE, '相反性别词必须被剥掉：' + s);
  });

  it('V49-④ desc 为空时兜底仍必须带性别（回归，别把老行为改丢）', () => {
    assert.match(mv.castPromptDesc({ gender: 'f', desc: '' }), FEMALE);
    assert.match(mv.castPromptDesc({ gender: 'm', desc: null }), MALE);
  });

  it('V49-⑤ 性别未知时不许冒充某一性（宁可中性，也不瞎猜）', () => {
    const s = mv.castPromptDesc({ gender: null, desc: '微醺夜色' });
    assert.doesNotMatch(s, FEMALE, '没有性别就别说 young woman，那是替用户编事实：' + s);
    assert.doesNotMatch(s, MALE, '同上：' + s);
    assert.match(s, /\byoung person\b|\bdancer\b|\bportrait\b/i, '至少要给出可生成的人像主体：' + s);
  });

  it('V49-⑥ desc 里的非性别细节必须保留（别为了性别把用户的话丢了）', () => {
    const s = mv.castPromptDesc({ gender: 'f', desc: 'red shirt, 微醺' });
    assert.match(s, /red shirt/, '细节丢了＝定妆照与用户意图脱钩：' + s);
    assert.match(s, /微醺/, '同上：' + s);
  });

  it('V49-⑦ 提示词长度上限 900 不许破（引擎侧有约束）', () => {
    const s = mv.castPromptDesc({ gender: 'f', desc: 'x'.repeat(2000) });
    assert.ok(s.length <= 900, '超长会被引擎截断/报错，必须在这层截：' + s.length);
  });
});
