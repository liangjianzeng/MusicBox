import io, json

p = 'contract/routes.json'
s = io.open(p, encoding='utf-8').read()

E = [
 {"id":"C-API-AGENT-LLM-CREATE-108","method":"POST","path":"/v1/agent/llm","module":"agent.js","auth":"user","authCalls":["userFromRequest"],"contract":"v5.5",
  "gated":"createAgentMode 关 ⇒ 404",
  "request":{"messages":"[{role∈system|user|assistant|tool, content}]，≤64 条，单条 ≤8000 字，总量 ≤200000 字",
             "tools?":"[{type:'function',function:{name,description,parameters}}]，≤32 个，name 唯一且匹配 ^[A-Za-z0-9_.:-]{1,64}$",
             "max_tokens?":"64..2000（默认 1024）",
             "session_id?":"as_*（须属主本人；他人 404；broken 409）",
             "turn_index?":"int（仅用于用量归因）"},
  "response":{"status":200,"body":"{session_id, choices:[{message:{content,reasoning,tool_calls?},finish_reason}], usage}"},
  "errors":["UNAUTHORIZED","NOT_FOUND","BAD_REQUEST","SESSION_BROKEN","SERVICE_UNAVAILABLE"],
  "credits":{"charged":0},
  "notes":"唯一端侧模型入口。**响应刻意不含 model/endpoint/engine**（v5.5.3）：客户端不该知道用的是哪个引擎。"
          "token 用量落 agent_usage（成本闸门要有可聚合的账本，塞 audit 就得全表扫 + 逐行 parse）；"
          "单回合预估 >24000 → 413（拦在发出请求之前，回完再拦 token 已经花了）；"
          "账号累计超 AGENT_TOKEN_BASE×FUSE_RATIO → 会话 broken + 409，文案不得许诺新开会话可重置。审计 agent.llm / agent.fuse。"},

 {"id":"C-API-AGENT-WEBSEARCH-CREATE-109","method":"POST","path":"/v1/agent/tools/web_search","module":"agent.js","auth":"user","authCalls":["userFromRequest"],"contract":"v5.5",
  "gated":"createAgentMode 且 agentWebSearch 任一关 ⇒ 404",
  "request":{"query":"string ≤200 字（服务端折叠空白后截断）"},
  "response":{"status":200,"body":"{ok, query_hash, results:[{title,url,snippet}], domains:{moods,genres,style_words,voice}, dropped[], artist_blocked, note, fenced}"},
  "errors":["UNAUTHORIZED","NOT_FOUND","BAD_REQUEST","UPSTREAM"],
  "credits":{"charged":0},
  "notes":"端侧唯一检索通道（v5.5.4）：App 不直连外部引擎，围栏/脱敏/审计只有一份实现。"
          "结果只映射到 dict.catalog() 四域，映射不上丢弃并如实报告（v5.5.6）；"
          "「像某艺人那样」句式 domains 强制为空且只给摘要（未经同意的声纹/风格克隆属深度合成违规，v5.2.5 同源）。"
          "无检索源时 ok=false 且明说没有源，**绝不返回空数组假装搜过了** —— 那会让模型以为世界没这信息而自行编造。"
          "域名映射只用摘要正文、不用用户原话（否则用户自述「女声」会被伪装成外部证据）。query 5 分钟缓存按 query_hash。审计 agent.web_search。"},

 {"id":"C-API-AGENT-SKILLS-READ-110","method":"GET","path":"/v1/agent/skills","module":"agent.js","auth":"user","authCalls":["userFromRequest"],"contract":"v5.5",
  "gated":"createAgentMode 关 ⇒ 404","request":{},
  "response":{"status":200,"body":"{rank:150, skills:[{name,description,rank,kind}]}"},
  "errors":["UNAUTHORIZED","NOT_FOUND"],"credits":{"charged":0},
  "notes":"rank 150 投递层（v5.5.12）：**只给目录不给正文**，正文按需 load 取 —— 常驻成本只付目录。"
          "服务端同名条目 rank 高于 APK 内置(100)，端侧 provider 按 rank 降序去重，因此**改技能正文不必发版**。"},

 {"id":"C-API-AGENT-SKILL-READ-111","method":"GET","path":"/v1/agent/skills/:name","module":"agent.js","auth":"user","authCalls":["userFromRequest"],"contract":"v5.5",
  "gated":"createAgentMode 关 ⇒ 404","request":{"name":"path，技能名"},
  "response":{"status":200,"body":"{name,description,body,rank,kind}"},
  "errors":["UNAUTHORIZED","NOT_FOUND"],"credits":{"charged":0},
  "notes":"正文按次取用。端侧必须**按会话去重**（同一会话重复装载直接返回已装载），否则每回合重贴一遍正文白烧 token。"
          "审计 agent.skill_load。"},

 {"id":"C-API-AGENT-MEMORY-READ-112","method":"GET","path":"/v1/agent/memory","module":"agent.js","auth":"user","authCalls":["userFromRequest"],"contract":"v5.5",
  "gated":"createAgentMode 关 ⇒ 404","request":{},
  "response":{"status":200,"body":"{memories:[{key,value,source,updated_at}]}"},
  "errors":["UNAUTHORIZED","NOT_FOUND"],"credits":{"charged":0},
  "notes":"只存「属于这个用户的口味」。数据走 catalog、方法走 skill、事实走这里（三层分工，v5.5.16）。"},

 {"id":"C-API-AGENT-MEMORY-UPDATE-113","method":"PUT","path":"/v1/agent/memory","module":"agent.js","auth":"user","authCalls":["userFromRequest"],"contract":"v5.5",
  "gated":"createAgentMode 关 ⇒ 404",
  "request":{"key":"^[a-z0-9_.:-]{1,48}$","value":"string ≤300 字","source?":"string ≤24 字"},
  "response":{"status":200,"body":"{ok:true, key, value}"},
  "errors":["UNAUTHORIZED","NOT_FOUND","BAD_REQUEST"],"credits":{"charged":0},
  "notes":"(user_id,key) 唯一约束 + UPSERT：同一偏好只有一份。允许无限堆积的话，"
          "半年后 prompt 里全是自相矛盾的历史残骸。审计 agent.memory_put。"},

 {"id":"C-API-AGENT-MEMORY-DELETE-114","method":"DELETE","path":"/v1/agent/memory/:key","module":"agent.js","auth":"user","authCalls":["userFromRequest"],"contract":"v5.5",
  "gated":"createAgentMode 关 ⇒ 404","request":{"key":"path"},
  "response":{"status":200,"body":"{ok:true, removed:bool}"},
  "errors":["UNAUTHORIZED","NOT_FOUND"],"credits":{"charged":0},
  "notes":"用户必须能删掉自己被打上的偏好 —— 只写不删等于把一次猜测永久固化成用户画像。"},
]

for e in E:
    for k in ('id', 'method', 'path', 'module', 'auth', 'contract'):
        assert e.get(k), (e['id'], k)
    assert e.get('response'), e['id']

# —— _meta 三处逐字段精确替换（不做整段 dump，避免重排整个文件造成万行 diff）——
a1 = '      "src/server/api/admin_ops.js",'
assert s.count(a1) == 1
s = s.replace(a1, a1 + '\n      "src/server/api/agent.js (智能体共创 · 伴创，契约 v5.5：LLM 代理 / 检索 / 技能投递 / 用户偏好)"'
              .replace(', (智能体', ', (智能体'), 1)
# 上一行会把 admin_ops 的结尾逗号顶掉，这里显式补回
s = s.replace('"src/server/api/admin_ops.js"\n      "src/server/api/agent.js',
              '"src/server/api/admin_ops.js",\n      "src/server/api/agent.js', 1)

a2 = '      "moduleRouteItems": 100,'
assert s.count(a2) == 1
s = s.replace(a2, '      "moduleRouteItems": 107, // +7：/v1/agent/* 七条（契约 v5.5 伴创）', 1)

a3 = '"core-builtin": 4 }'
assert s.count(a3) == 1
s = s.replace(a3, '"core-builtin": 4, "agent": 7 }', 1)

# —— routes 文本追加，沿用原有单行紧凑排版 ——
tail = '\n  ]\n}'
s2 = s.rstrip()
assert s2.endswith(tail), repr(s2[-20:])
head = s2[:-len(tail)].rstrip()
assert head.endswith('}')
lines = [json.dumps(e, ensure_ascii=False, separators=(', ', ': ')) for e in E]
out = head + ',\n' + ',\n'.join('    ' + ln for ln in lines) + tail + '\n'

json.loads(out)  # 必须可解析才落盘
io.open(p, 'w', encoding='utf-8').write(out)
print('routes.json 追加 %d 条；总条目 %d；JSON 可解析' % (len(E), len(json.loads(out)['routes'])))
