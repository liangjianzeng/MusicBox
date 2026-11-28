'use strict';
// V45 · 送引擎的图必须先等比裁切，**不许拉伸**（2026-11-28）
//
// 起因是实测，不是审美：真人通道把用户原片**原样** uploadAsset 进 ComfyUI 当身份母版，
// 而 h3-image-photo 的条件里写死 width/height（864×1536＝0.5625），夹具原片实测
// **1280×2783＝0.46**。宽高比不等时模型只能把人拉瘦/压扁去同时满足"像素"和"条件"，
// 端上看到的就是脸被拉长+美颜化。cast_video 的 FIRST_FRAME（736×1312）同理。
// 规则只有一条：**宁可裁边，也不许拉伸**（人物照主体在中央，居中裁切是明确取舍）。
//
// 判词纪律（§6.3）：②跑真 ffmpeg 做**几何**判定（不是看文件大小糊弄），用 PPM 裸像素
// 自己解析，不引额外依赖；破坏验证见 doctest 说明（把 increase 换成直接 scale 即红）。
const { describe, it } = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const mv = require('../../src/executor/lanes/mv.js');

// ---- PPM(P6) 裸像素读写：不依赖 PIL/opencv，几何断言才可信 ----
function writePpm(abs, w, h, painter) {
  const buf = Buffer.alloc(w * h * 3);
  for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) {
    const c = painter(x, y) || [128, 128, 128];
    const o = (y * w + x) * 3;
    buf[o] = c[0]; buf[o + 1] = c[1]; buf[o + 2] = c[2];
  }
  fs.writeFileSync(abs, Buffer.concat([Buffer.from('P6\n' + w + ' ' + h + '\n255\n', 'ascii'), buf]));
  return abs;
}
function readPpm(abs) {
  const b = fs.readFileSync(abs);
  let p = 0; const tok = () => { while (p < b.length && /\s/.test(String.fromCharCode(b[p]))) p++;
    let s = ''; while (p < b.length && !/\s/.test(String.fromCharCode(b[p]))) { s += String.fromCharCode(b[p]); p++; } return s; };
  assert.strictEqual(tok(), 'P6', 'V45 夹具必须是 P6 PPM，实际 ' + abs);
  const w = Number(tok()), h = Number(tok()), max = Number(tok());
  assert.strictEqual(max, 255, 'V45 PPM 必须是 8bit');
  return { w, h, data: b.subarray(p + 1) };
}
// 红块包围盒（R 高 G/B 低）
function redBox(img) {
  let x0 = -1, y0 = -1, x1 = -1, y1 = -1, n = 0;
  for (let y = 0; y < img.h; y++) for (let x = 0; x < img.w; x++) {
    const o = (y * img.w + x) * 3;
    if (img.data[o] > 150 && img.data[o + 1] < 90 && img.data[o + 2] < 90) {
      n++; if (x0 < 0 || x < x0) x0 = x; if (x > x1) x1 = x;
      if (y0 < 0 || y < y0) y0 = y; if (y > y1) y1 = y;
    }
  }
  return n ? { x0, y0, x1, y1, w: x1 - x0 + 1, h: y1 - y0 + 1, n } : null;
}
const SRC_W = 1200, SRC_H = 400, BOX = { x: 500, y: 150, w: 200, h: 100 }; // 源里红块＝2:1
const isRed = (x, y) => x >= BOX.x && x < BOX.x + BOX.w && y >= BOX.y && y < BOX.y + BOX.h;

function tmpDir(tag) { const d = fs.mkdtempSync(path.join(os.tmpdir(), 'v45-' + tag + '-')); return d; }

describe('V45 · 送引擎图的等比裁切（防拉伸是硬约束）', () => {
  it('V45-① 裁切 filter 必须是"等比填满+居中裁"，不许出现拉伸/加黑边写法', () => {
    const vf = mv.coverCropVf(865, 1537); // 奇数入参必须被拉成偶数（H3 patch (1,2,2) 要偶数边）
    assert.match(vf, /force_original_aspect_ratio=increase/, 'V45-① 必须等比放大铺满，实际 ' + vf);
    assert.match(vf, /crop=864:1536/, 'V45-① 必须居中裁到偶数目标尺寸，实际 ' + vf);
    assert.ok(!/force_original_aspect_ratio=decrease/.test(vf), 'V45-① decrease+pad 是"加黑边"写法，人物镜不许用：' + vf);
    assert.ok(!/pad=/.test(vf), 'V45-① 不许用 pad（黑边凑尺寸）：' + vf);
    assert.strictEqual(mv.evenDown(865), 864, 'V45-① 奇数必须向下取偶');
    assert.strictEqual(mv.evenDown(3), 2, 'V45-① 极小值兜底为 2');
    assert.ok(mv.aspectClose(864 / 1536, 736 / 1312), 'V45-① 0.5625 与 0.5610 应视为一致（差 0.27%）');
    assert.strictEqual(mv.aspectClose(1280 / 2783, 864 / 1536), false,
      'V45-① 实测原片 0.46 对生成档 0.5625 必须判"不一致"，否则就放行了拉伸');
  });

  it('V45-② 真跑 ffmpeg：宽高比不一致时等比裁切，几何不许被拉', async () => {
    const dir = tmpDir('geom');
    const src = writePpm(path.join(dir, 'src.ppm'), SRC_W, SRC_H, (x, y) => (isRed(x, y) ? [255, 0, 0] : [128, 128, 128]));
    const ctx = { workDir: dir, log: () => {} };
    const r = await mv.prepareImageForEngineAbs({}, ctx, src, 100, 100, '判词');
    assert.ok(r.cropped, 'V45-② 0.46 → 1:1 必须走裁切，实际 cropped=' + r.cropped);
    assert.ok(fs.existsSync(r.abs), 'V45-② 裁切产物必须存在');
    const img = readPpm(r.abs);
    assert.deepStrictEqual([img.w, img.h], [100, 100], 'V45-② 输出尺寸必须等于生成档，实际 ' + img.w + '×' + img.h);
    const box = redBox(img);
    assert.ok(box, 'V45-② 裁切后主体红块还在（居中裁不许把它裁掉），实际没找到红像素');
    const ratio = box.w / box.h;
    assert.ok(ratio > 1.6 && ratio < 2.4,
      'V45-② 红块源比 2:1，输出必须仍是 2:1（等比）；被拉伸会掉到 ~0.667。实测 '
        + box.w + '×' + box.h + ' ＝ ' + ratio.toFixed(3));
  });

  it('V45-③ 宽高比一致时不许无谓重编码（原图直用，避免二次压缩）', async () => {
    const dir = tmpDir('same');
    const src = writePpm(path.join(dir, 'same.ppm'), 540, 960, () => [10, 20, 30]); // 9:16 与生成档一致
    const ctx = { workDir: dir, log: () => {} };
    const r = await mv.prepareImageForEngineAbs({}, ctx, src, 270, 480, '判词');
    assert.strictEqual(r.cropped, false, 'V45-③ 比例一致却重编码＝白掉一代画质，实际 cropped=' + r.cropped);
    assert.strictEqual(r.abs, src, 'V45-③ 必须原样返回源文件');
    assert.strictEqual(mv.coverCropVf(0, 0).includes('crop=2:2'), true, 'V45-③ 兜底不许产出 0 尺寸 filter');
  });

  it('V45-④ 源图不存在必须报错，不许静默拿未裁的图去送引擎', async () => {
    const dir = tmpDir('missing');
    await assert.rejects(
      () => mv.prepareImageForEngineAbs({}, { workDir: dir, log: () => {} }, path.join(dir, 'nope.ppm'), 100, 100, '判词'),
      (e) => {
        assert.ok(/BAD_PARAMS|FFMPEG/.test(String((e && (e.code || e.failCode || e.message)) || '')),
          'V45-④ 必须带明确错误码，实际 ' + JSON.stringify((e && (e.code || e.failCode || e.message)) || String(e)));
        return true;
      },
      'V45-④ 源图缺失却成功返回＝会把未裁的旧图送去，必须拒绝');
  });

  it('V45-⑤ 四个送引擎入口都必须先过裁切（回归锁：不许退回原图直传）', () => {
    const src = fs.readFileSync(path.join(__dirname, '..', '..', 'src', 'executor', 'lanes', 'mv.js'), 'utf8');
    const raw = ['fs.readFileSync(portraitAbs)', 'fs.readFileSync(firstSrcAbs)', 'fs.readFileSync(vrAbs)', 'fs.readFileSync(ffAbs)'];
    for (const s of raw) {
      assert.ok(!src.includes(s),
        'V45-⑤ 检测到未经裁切的直传写法 ' + s + '：原片/首帧必须先 prepareImageForEngineAbs 再上传');
    }
    const uploads = (src.match(/comfy\.uploadAsset\(/g) || []).length;
    const crops = (src.match(/prepareImageForEngineAbs\(/g) || []).length;
    assert.ok(crops >= 4, 'V45-⑤ 至少四处入口要裁（定妆原片/定妆首帧/角色镜垫图/镜头首帧），实际 ' + crops);
    assert.ok(uploads >= 4, 'V45-⑤ 上传点数量对不上（改动是否漏接？）：uploadAsset=' + uploads);
  });
});
