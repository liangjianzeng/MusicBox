import io

OLD_PARAMS = """    params: {
      mood: { kind: 'string', min: 1, max: %s.mood, optional: true }, // 单一真源，防与%s漂移
      vocal: { kind: 'enum', values: ['song', 'instrumental', 'unknown'], optional: true },
      sec: { kind: 'integer', min: config.gen.sec_min, max: config.gen.sec_max, optional: true },
      bpm: { kind: 'integer', min: 40, max: 200, optional: true },
      count: { kind: 'integer', min: config.gen.count_min, max: config.gen.count_max, optional: true },
      scene_desc: { kind: 'string', min: 1, max: 300, optional: true },
    },"""

NEW_PARAMS = """    // 参数表收敛到 core/fields.SET_CARD_PARAMS（唯一真源，v5.5.9）：
    // 此前 governance_core 会把未声明的键静默丢掉，漏抄 genre_hypotheses/voice 就表现为
    // 「助手说改好了，卡其实没动」且零报错。加参数只改 core/fields.js 一处。
    params: FL.SET_CARD_PARAMS,"""


def patch(path, pairs):
    s = io.open(path, encoding='utf-8').read()
    for a, b in pairs:
        if a not in s:
            raise SystemExit('NOT FOUND in %s >>> %s' % (path, a[:90]))
        s = s.replace(a, b, 1)
    io.open(path, 'w', encoding='utf-8').write(s)
    print('patched', path)


# 1) l2music/governance.js
patch('src/server/l2music/governance.js', [
    ("const core = require('../l2/governance_core');",
     "const core = require('../l2/governance_core');\nconst FL = require('../core/fields');"),
    (OLD_PARAMS % ('core.FIELD_LIMITS', '助手侧'), NEW_PARAMS),
])

# 2) l2assistant/core.js
patch('src/server/l2assistant/core.js', [
    (OLD_PARAMS % ('gov.FIELD_LIMITS', ' l2music'), NEW_PARAMS),
])

# 3) l2music/execute.js 透传键列表
patch('src/server/l2music/execute.js', [
    ("    for (const k of ['mood', 'vocal', 'sec', 'bpm', 'count', 'scene_desc']) if (args[k] !== undefined) body[k] = args[k];",
     "    // 键列表取自唯一真源（v5.5.9），不再手抄：漏一个键就是「说了改好了但卡没变」\n"
     "    for (const k of require('../core/fields').SET_CARD_KEYS) if (args[k] !== undefined) body[k] = args[k];"),
])

# 4) l2assistant/facade.js sanitizePlan
patch('src/server/l2assistant/facade.js', [
    ("  else if (tool === 'music.set_card') {\n    for (const k of ['mood', 'vocal', 'sec', 'bpm', 'count', 'scene_desc']) if (plan.args[k] !== undefined) args[k] = plan.args[k];\n  }",
     "  else if (tool === 'music.set_card') {\n"
     "    // 键列表与治理层共用 core/fields.SET_CARD_KEYS（v5.5.9）：模型能填什么、能落什么，只有一份答案\n"
     "    for (const k of require('../core/fields').SET_CARD_KEYS) if (plan.args[k] !== undefined) args[k] = plan.args[k];\n"
     "  }"),
])

# 5) api/intent.js：patchIntentInternal 承接 voice 承载位
patch('src/server/api/intent.js', [
    ("  if (has('scene_desc')) {",
     "  if (has('voice')) {\n"
     "    // v5.5.9「谁来唱」：独立承载位，不再靠把女声/男声塞进 genre_hypotheses 的 tags 里猜\n"
     "    const v = String(body.voice || '').trim().slice(0, 24);\n"
     "    if (!v) throw new U.ApiError('BAD_REQUEST', 'voice 不能为空');\n"
     "    rules.moderateFields([v]);\n"
     "    card.voice = v;\n"
     "    fields.push('voice');\n"
     "  }\n"
     "  if (has('scene_desc')) {"),
    ("    'UPDATE intent_cards SET mood=?,genre_hypotheses=?,vocal=?,scene_desc=?,duration_hint=?,gen_params=?,updated_at=? WHERE id=?',\n"
     "    card.mood.join(','), card.genre_hypotheses.join(','), card.vocal, card.scene_desc, card.duration_hint,\n"
     "    U.jstr(gp), U.nowIso(), row.id);",
     "    'UPDATE intent_cards SET mood=?,genre_hypotheses=?,vocal=?,voice=?,scene_desc=?,duration_hint=?,gen_params=?,updated_at=? WHERE id=?',\n"
     "    card.mood.join(','), card.genre_hypotheses.join(','), card.vocal,\n"
     "    has('voice') ? card.voice : (row.voice == null ? null : row.voice),\n"
     "    card.scene_desc, card.duration_hint, U.jstr(gp), U.nowIso(), row.id);"),
])

print('ALL OK')
