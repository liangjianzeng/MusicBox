# MusicBox · 冻结契约 v1（多智能体并行施工的唯一真源）

> 各施工方（server / executor+workers / app / tests）**只以本文档为接口真源**。改动契约必须先改本文档。
> 架构背景见 `docs/musicbox-architecture-design.md`（§1 拓扑、§3 服务端、§5 API、§6 序列）。
> **2026-11-24：v2 · MV 契约增量（v2.0–v2.17）全部冻结**——二期施工基线；后续改动走「改契约→改码→回归 V13–V16」流程（真机遗留见施工计划 §3/§6.3）。

## 0. 全局约定

- **端口/端点（2026-11-23 定稿）**：Music API `:7900`；**ACE-Step 1.5 = 5060 Ti 服务**（剧场现有只读复用，`cfg.musicUrl` 默认 `http://127.0.0.1:8190`）；SenseVoice（执行器同机 CPU）`:8191`；**多模态 LLM/VLM = DGX Spark 已托管的 qwen38-fp4（OpenAI 兼容，单端点兼顾文本与图像）**，基址 `cfg.llmVlmUrl`（默认 `http://127.0.0.1:8193/v1`，环境变量 `MB_LLM_VLM_URL` 覆盖；**内网实测真值 `http://192.168.1.10:8090/v1`**，见 deploy/spark/README）——**不再自建 vLLM 双实例**。思考模型输出带 `reasoning`，客户端按 `content || reasoning` 兜底（2026-11-23 实测）。
- **语言与代码风格（服务端/执行器）**：Node.js ≥22，**零 npm 依赖**（只用 `node:` 内建模块，DB 用 `node:sqlite`），CommonJS，`"use strict"`，中文简短注释（剧场风格：文件头注明职责与日期）。运行时数据一律 `var/`（DB=`var/db/musicbox.sqlite`，音频=`var/out/<yyyy-mm>/`）。
- **错误约定**：HTTP 2xx=成功（直接返回业务 JSON，无 envelope 包装）；4xx/5xx=`{code, message}`。常用 code：`UNAUTHORIZED/ FORBIDDEN / NOT_FOUND / BAD_REQUEST / RATE_LIMITED / CREDITS_NOT_ENOUGH / MODERATION_BLOCK / INTERNAL`。
- **鉴权**：请求头 `Authorization: Bearer <access_token>`。执行器接口另用 `X-Executor-Token`（配置 `executorToken`）。
- **URL 字段**：所有返回给 App 的文件一律给**绝对 URL**（`cfg.publicBaseUrl + /f/...`），字段名 `*_url`。**部署纪律（2026-11-23 真机实测）**：`MB_PUBLIC_BASE_URL` 必须配置为**客户端可达地址**（真机=局域网/Tailscale IP；模拟器=10.0.2.2）；该值在 complete 时写死进 `*_url`，留默认 `127.0.0.1` 会使真机播放全挂。
- **用户面纪律**：任何引擎型号名（ACE-Step/Qwen/SenseVoice…）**不得出现在面向用户的字符串**；AI 生成内容必须带 `ai_label` 标记。
- **LLM 可选性**：`:8193` 不可达时，服务端必须走**确定性启发式兜底**（mood 关键词典），不得报错中断流程（confidence 降低即可）。开发机没有 GPU 服务也能全链路跑通。
- **Mock 执行器**：`EXECUTOR_MOCK=1` 时执行器对 `music/intent_voice` lane 产出**有效静音/正弦 wav**（真实可播放），保证无 GPU 环境端到端验收。

## 1. 积分口径（可调，集中 `config.js`）

| 项 | 值 |
|---|---|
| 每日免费积分 | 50（游客与注册用户同），不结转 |
| generate 每候选 | 15（默认 count=3 → 45） |
| adjust（微调 variation） | 10 |
| extend / cover | 20 |
| dsp | 5 |
| 失败 | 自动全额 refund（ledger reason=refund） |

## 2. REST 契约（前缀 `/v1`）

### 认证与账户
```
POST /v1/auth/guest {device_key}     → 200 {access_token, refresh_token, first_time, user:{id, nickname, is_guest:true}}
POST /v1/auth/claim {device_key, recovery_code} → 200 {access_token, refresh_token, first_time:false, recovered:true, user}
                          # 换机/重装后用**备份码**认领自己的老身份：按 sha256(备份码) 命中 users.recovery_hash 才允许；
                          # 命中后 guest_key=sha256(device_key)，该用户**旧会话全部作废**。备份码不对 → 401，
                          # 绝不允许"知道 user_id 就认领"（游客号是匿名身份，别的信息都不构成所有权证明）。
POST /v1/auth/recovery/rotate (需鉴权) → 200 {recovery_code}
                          # 重新生成备份码：旧码当场失效。**只回显这一次**，库里只存 sha256，
                          # 不存在任何读回旧码的接口（要换码只能 rotate）—— 备份码等同账号凭证。
                          # device_key 必填且 ≥16 字符（客户端 Random.secure 生成的 64 位 hex，只生成一次、永不重生成）；
                          # 缺失/过短 → 400 BAD_REQUEST，**禁止**静默建号（旧行为：无锚点每次 INSERT 新号返回 200 → 用户作品"全没了"）
                          # first_time=true 表示本次新建了账号，客户端必须可对用户说明；同一 device_key 复用则 false
POST /v1/auth/phone/request-code   {phone}         → 200 {sent:true}；DEV_OTP=1 时验证码固定 888888
POST /v1/auth/phone/verify         {phone, code}   → 200 {access_token, refresh_token, user:{id,nickname,is_guest:false}}
POST /v1/auth/refresh              {refresh_token} → 200 {access_token, refresh_token}
GET  /v1/me                        → 200 {user:{id,nickname,phone_masked,is_guest}, credits:{balance, daily_quota, daily_used}, prefs:{}}
```

### 文本创作线
```
POST /v1/works/generate   {mode:"simple"|"custom", prompt?, lyrics?, tags?, mood?, bpm?, sec?(15-240,默认45), count?(1-4,默认3), persona_id?,
                          seed?|seed_base?(0-2147483647，锁定复现基准，候选依次 +0/+1/+2), instrumental?(bool，显式表态优先于「空歌词即纯音乐」推断)}
                          → 202 {job_id, credits_charged, idempotent:false|true}
                          # 幂等键=hash(user_id+归一化参数，含 seed/instrumental)；重复提交返回同一 job（idempotent:true，不重复扣分）
GET  /v1/jobs/:id         → 200 {id, type, status:"queued"|"leased"|"running"|"done"|"failed"|"canceled",
                          gen?:{lyrics,mood,bpm,sec,tags,instrumental} // 用户自己提交的输入回显（v3.3：候选/暂存架要能回看歌词，不许"用完就丢"）；payload 未落时缺省
                                 progress:0-100, note, candidates:[candidate]|null,
                                 error:{code,message}|null, result_work_id|null}
    candidate = {id, seq, title, audio_url, duration_sec, format:"mp3", waveform_url|null, meta:{}}
    # format=转码后的播放档 mp3（transcode 完成后 job 才算 done）；wav master 另存，供导出/seed-pack
    # 降级语义（2026-11-23 裁决，DEV-TXFAIL）：transcode 子任务永久失败（attempts 耗尽）→ 父 job 仍 done，
    #   候选保持 wav master（format="wav"、waveform_url=null、audio_url=master 直发、result.meta.degraded=true），
    #   **不退款**（生成本身成功、产物真实可播；转码失败属环境/执行器侧问题）；全部子任务 failed 且候选为空才 failed+refund。
# /f/* 为公共静态读（文件名为不可猜 id，无鉴权；生产由 Nginx 接管）
POST /v1/works/:id/adopt  {candidate_id}      → 200 {work}
GET  /v1/works            ?mine=1|public=1&genre&mood&bpm_min&bpm_max&q&cursor → 200 {items:[work], next_cursor}
GET  /v1/works/:id        → 200 {work, lineage_parents:[work(简)], children_count}
PATCH /v1/works/:id       {title?/mood?/genres?/rating?(1-5)/visibility?} → 200 {work}
```

### work 形状（全接口一致）
```js
work = { id, title, status:"draft"|"published"|"retired", mood, genres:[], bpm, duration_sec,
  lyrics, language, gen:{engine, seed}, lineage:{kind:"origin"|"adjust"|"variation"|"extend"|"cover", parent_id, depth},
  persona_id, rating, ai_label:true, visibility:"private"|"public",
  audio_url, waveform_url, created_at }
```

### 多模态意图线（M1）
```
POST /v1/intent/voice   multipart(field=file; m4a/wav ≤10MB ≤60s) → 202 {intent_id}
POST /v1/intent/image   multipart(field=file; jpg/png ≤8MB)       → 202 {intent_id}
POST /v1/intent/text    {text; hint?; intent_id?}                 → 202 {intent_id}   # v3.2：端侧转写/确认页改字→只过理解不过 ASR；带 intent_id 原地重编译并清空旧答案
GET  /v1/intent/:id     → 200 {intent}                            # v3.2 起 intent 含 source_text/degraded
GET  /v1/health/speech  → 200 {asr:{ok,reason,model_loaded?,device?}, checked_at}   # v3.2：语音自检（公开，探测缓存 15s）
POST /v1/intent/:id/answer {answers:[{q_idx, option_idx}]} → 200 {intent}   # 可能追加新题，status 仍 clarifying；≤2 轮
PATCH /v1/intent/:id       {mood?/vocal?/genre_hypotheses?/scene_desc?/sec?/bpm?/count?} → 200 {intent}   # 卡面「点改」唯一落库通道（v2.19）
POST /v1/intent/:id/generate → 202 {job_id}    # 仅 status=ready 可调；卡变 consumed
POST /v1/works/:id/adjust  {text} → 200 {understood:true, job_id} | {understood:false, clarify:"…"}
```

**卡面编辑纪律（v2.19 新增，服务端强制）**：`PATCH` 是意图卡「可点改」的唯一生效路径——App 在卡面上改 mood/vocal/流派/描述/时长/BPM/候选数后必须回传，否则 `generate` 只会按服务端卡面出稿（"能看不能改"视为缺陷）。
- `status=consumed` 一律拒（`BAD_REQUEST`，与 generate 同口径，防改卡后重复派单）；`clarifying`/`ready` 可改，且**编辑不改变 status、不消耗澄清轮次、不动 confidence**。
- 字段裁剪：`mood` ≤3 项（每项 ≤20 字）、`genre_hypotheses` ≤3 项、`vocal ∈ song|instrumental|unknown`、`sec ∈ [G.sec_min,G.sec_max]`、`bpm ∈ [40,200]`、`count ∈ [G.count_min,G.count_max]`；越界 `BAD_REQUEST`，空数组表示"清空该项"。
- `scene_desc` ≤300 字且过审核词库（命中 `MODERATION_BLOCK`）。
- 结构化生乐参数（`sec/bpm/count/tags`）落 `intent_cards.gen_params`（JSON），与卡面同源于一次 PATCH；每次 PATCH 全量替换 gen_params 中提交的键。

**generate 参数优先级（v2.19 明确）**：`gen_params`（用户显式点改）> 卡面（AI 推测/答题回填）> 服务端默认。即 `sec/bpm/count/tags` 取 `gen_params` 覆盖值，缺省回退卡面推导；`mood` 取卡面首项（卡面即 PATCH 后的值）；`instrumental = gen_params.instrumental ?? (vocal==="instrumental")`；`count` 缺省用 `config.gen.count_default`。

### intent 形状
```js
intent = { id, source_kind:"voice"|"image"|"text", status:"clarifying"|"ready"|"consumed",
  mood:[], scene_desc, genre_hypotheses:[], vocal:"song"|"instrumental"|"unknown",
  duration_hint, confidence:0-1,
  questions:[{q_idx, q, options:[{idx, label}], recommended_idx}],   # options 恒 2-4 个
  answers:[{q_idx, option_idx}], created_at }
```
**澄清纪律（服务端强制）**：总轮次 ≤2、每轮 ≤2 题、每题必带 `recommended_idx`、`confidence≥0.75` 时 questions 为空数组直接 ready。

### 声音人格 / 谱系 / DSP / 分享
```
GET  /v1/personas                        → 200 {items:[{id,name,is_public,use_count,created_at}]}
POST /v1/personas                        multipart(name,file; 20-40s 音频) → 200 {persona}
POST /v1/works/:id/to-persona            {name?,start_sec?,seconds?(默认28，clamp 到 20-40)} → 200 {persona}   # 从自己作品取一段当声纹
                          # 服务端裁剪后**必须**落 var/voices（voice_ref 带 voices/ 前缀，不在 /f/* 内，对齐 v5.2.1）；
                          # 裁剪工具不可用 → 503 NOT_READY 明确指引改走录音登记，**禁止**静默退化为"整条作品当声纹"（2026-11-27 修的旧 bug）
POST /v1/works/:id/extend  {sec}         → 202 {job_id}
POST /v1/works/:id/cover   {persona_id}  → 202 {job_id}
POST /v1/works/:id/variation {delta:{tags?/mood?/bpm?/seed?}} → 202 {job_id}
POST /v1/works/:id/dsp     {op:"trim"|"fade"|"pitch"|"tempo"|"concat"|"slice", params} → 202 {job_id}
GET  /v1/works/:id/seed-pack           → 200 {seed_pack:{prompt, tags, bpm, sec, seed, engine}}
POST /v1/works/:id/report {reason}       → 200 {ok:true}   # M2 前仅落审计
```

## 3. WSS 事件（`/ws?token=<access_token>`，消息均为 JSON）

```
{type:"job.progress", job_id, progress, note}
{type:"job.done",     job_id, result:{candidates:[candidate]} , error:null}
{type:"job.done",     job_id, error:{code,message}}          # 失败
{type:"intent.card",  intent_id, status}
{type:"credit.delta", delta, balance_after}
```

## 4. 执行器拉单协议（executor → API，全部带 `X-Executor-Token`）

```
POST /executor/register   {lanes:["music","intent","ffmpeg"], version} → 200 {executor_id, poll_interval_ms:1500}
POST /executor/poll       {lanes:[...]}     → 200 {job: leaseJob|null}   # 服务端最多挂起 25s（long-poll）
    leaseJob = {id, type, payload, lease_expire_at}   # 租约 10min；心跳续租
POST /executor/jobs/:id/progress {progress:0-100, note}     → 200 {ok:true}
POST /executor/jobs/:id/complete multipart(files=...若干文件, result=JSON 字符串) → 200 {ok:true}
    # result 中 files 字段为 {logical_name: "上传时文件字段名"}，服务端落 var/out 并生成 *_url 回填 job.result
POST /executor/jobs/:id/fail    {code, message}             → 200 {ok:true}   # attempts<3 自动回队，否则 failed+refund
POST /executor/heartbeat {job_id?}                          → 200 {ok:true, lease_extended}
```

### job payload 契约
```js
// type="music"（lane music）——payload 与剧场 :8190 协议对齐
{ mood, tags, lyrics, bpm, sec, count, seed_base, instrumental,
  persona: {ref_abs_path, cover_strength, clone_mode:"fast"|"full"} | null,   // 两段式克隆由执行器编排
  candidates: [{seq, seed_delta}] }   // 每候选一条；执行器逐条调 :8190 POST /music
// :8190 请求体: {mood, seconds, seed, tags, bpm, lyrics, prompt, instrumental, ref_audio?, cover_strength?, src_audio?}
//   引擎侧 pydantic 严格校验（2026-11-23 实测 422 教训，执行器负责归一化）：
//   tags=逗号分隔**字符串**（非数组）；bpm=null 或 30-300（0 非法，缺省勿发）；seconds∈[15,180]（API 层 15-240，超 180 执行器截断）；mood 必填≥1 字
// :8190 响应:   {file, seconds, seed, gen_seconds, vram_peak_mb, task_type}

// type="intent_voice"（lane intent）——payload {upload_path}
//   执行器：POST :8191 /asr {path} → {text, emotion, events[], duration}
//           POST ${llmVlmUrl}/chat/completions（qwen38-fp4 OpenAI 兼容，system=prompts/intent 编译指令）→ IntentCard JSON
//           complete(result=IntentCard JSON)；端点不可达→执行器本地词典启发式编译（confidence<0.5）

// type="intent_image"（lane intent）——payload {upload_path}
//   执行器：POST ${llmVlmUrl}/chat/completions（多模态：content 含 image_url base64 data URL）→ 场景描述 → 同上编译

// type="transcode"（lane ffmpeg）——payload {src, targets:["mp3","peaks"]}
//   产物：同目录 <name>.mp3（320k）与 <name>.peaks.json（峰值数组 400 点）→ 回填 work/candidate 的 *_url

// type="dsp"（lane ffmpeg）——payload {op, src, params}
//   trim{start_sec,end_sec} fade{in_sec,out_sec} pitch{semitones} tempo{factor} concat{srcs[]} slice{start_sec,duration}
//   ffmpeg 参数基线：变速不变调=atempo；变调不变速=asetrate+aresample+atempo 补偿；fade=afade；concat=concat filter
```

## 5. 文件归属（并行施工边界）

| 施工方 | 独占目录 |
|---|---|
| server | `src/server/**` |
| executor+workers | `src/executor/**`、`src/workers/**`、`deploy/**`、`spikes/**` |
| app | `src/app/**` |
| tests | `test/**`、根 `README.md` |

公共只读：`CONTRACTS.md`、`docs/`。运行时 `var/` 由 server/executor 启动时自建。

---

# v2 · MV 契约增量（2026-11-24）

> 二期 MV 创作（N0 无口型闭环）契约增量。v1 全条不变。本段冻结素材来自 docs/musicbox-phase2-mv-plan.md、docs/musicbox-phase2-architecture-design.md（§5 DDL / §6 API / §7 S5/S7/S8）；与 v1 冲突一律以本段/架构 §12 次序（契约>架构>施工）裁决。
> **本段只冻结契约，不含实现**：未登记的端点（boot/preview/suggest/assistant/tickets 等）显式延期至下一版契约。

## v2.0 范围与纪律

- **端点总开关**：`config.mv.enabled`（默认 false）。关闭时 /v1/mv/* 一律 404 `NOT_FOUND`（保留 v1 零影响）。二期启用时才放行。
- **双形态**：歌唱曲（work.lyrics 非空 → kind='vocal'）/ 纯音乐（无歌词 → kind='instrumental'）。
- **计费纪律（照 v1）**：先扣后派单；失败 engine 全额 refund；系统自动补拍（initiated_by=system）恒免费；摄影/封面等成片 `ai_label` 恒 1；用户 face 上传走 PIPL 最小化（consent + 72h TTL）。
- **错误码**：沿 v1（UNAUTHORIZED/FORBIDDEN/NOT_FOUND/BAD_REQUEST/RATE_LIMITED/CREDITS_NOT_ENOUGH/MODERATION_BLOCK/INTERNAL + 新增 409 STALE / NOT_READY）。
- **幂等纪律**：项目级幂等键=hash(user+work_id+kind)；重建同一活跃项目一律 409（状态非 canceled/failed）。

## v2.1 REST（前缀 /v1，2xx 裸 JSON，错误 {code,message}）

```
POST /v1/mv/projects          {work_id, brief?, character?:{gender:'m'|'f', source:'upload'|'ai', image_id?, name?}}
                              → 201 {project}                       # 免积分；N1 单主演（D3）
                              # work_id 须属于当前用户；kind=lyrics 非空→'vocal'，否则 'instrumental'
                              # 同一 work_id 已有未结束（status∉failed/canceled）项目 → 409
POST /v1/mv/image             multipart(file; jpg/png ≤8MB)        → 200 {image_id}
                              # 魔数实测（JPEG FFD8FF / PNG 89504E47）+ sha256 去重 + consent 前置
                              # consent 必填 form 字段 consent='true'，缺失 → 400（PIPL 勾选前置）
                              # 存储 var/uploads（kind='mv_portrait'，owner=当前用户）+ 72h TTL 同 v1 uploads
POST /v1/mv/projects/:id/cast/confirm  {character_id, cast_image_url, frame_sel[]:{url,score,sel}}
                              → 200 {character}                  # 拍板固化 viewRefs（身份真源）
                              # 校验 project 存在/归属 + character 归属 project；frame_sel 镜头级勾选
### v2.23 定脸方案点（cast_method，2026-11-26 · 方案一默认）

> 编号更正（2026-11-27）：本节此前误标 `v2.19`，与音乐线「意图卡点改落库」重号。
> 保留 `v2.19`＝音乐线意图卡点改（v1 §2 与 V8 的引用指向它，零改动）；定脸方案点改号 `v2.23`。语义未变。
- **分支点**：`mv_characters.cast_method`（每角色独立）+ `mv_projects.cast_method`（项目级覆盖/继承基线）。
- **白名单**：`i2v_first_frame`（**默认＝方案一**）、`h3_image_cast`（遗留，已证伪，仅显式启用）、`ref2va`、`likeness_lora`（未来）。
- **上传角色图后默认走方案一**：`POST /v1/mv/projects` 接受 `character.cast_method`（或顶层 `b.cast_method`），缺省/非法一律回退 `i2v_first_frame`；非法值 → 400。
- **统一定妆派发**：`POST /jobs {type:"cast", params:{cast_method?}}` 按 `cast_method` 分流 → `i2v_first_frame`=`mv_cast`（20⚡，女主原图 I2V 首帧直出定妆视频+抽帧+逐帧 facegate）；`h3_image_cast`=`mv_cast_image`（10⚡，遗留）。幂等键含 `cast_method`，不同方案各自幂等。
- **方案一实现**（executor `lanes/mv.js` `realCastI2V`）：女主原图 `portrait_path` → `h3-fl2va` I2V（首帧锁脸，SP6 方法 A/B：首帧+prompt 换景/转头）→ ffmpeg 抽 ~13 帧 → facegate 逐帧对照原图（score/yaw/pitch/pass）。与遗留 `realCastVideo`（取 candidate 为首帧）共享 `castI2VCore` 抽帧/facegate 核心。
- **默认不可被静默切**：新增方案只往白名单追加，默认恒 `i2v_first_frame`；回滚靠项目/角色级 `cast_method='h3_image_cast'`（显式、可逐项目）。
- **形状**：`characterShape` 输出新增 `cast_method`（缺省回填 `i2v_first_frame`）。

PATCH /v1/mv/projects/:id     {title?, brief?, script_json?, queue_mode?:'normal'|'night', ver}
                              → 200 {project} | 409 STALE        # ver CAS（script_ver 恒≥1）
GET  /v1/mvs                  ?mine=1&cursor                      → 200 {items:[mv], next_cursor}
GET  /v1/mv/projects/:id      → 200 {project, characters[], shots[], tickets:[pending]}
GET  /v1/mv/projects/:id/report → 200 {align_report, sync_dist, phrase_hit, degraded_shots[]}   # STUB（全 0，诚实标注）
POST /v1/mv/projects/:id/cancel → 200 {refunded}                    # 未拍镜 reserved credit 全额 refund（账本核算，≥0），status→canceled
```

语义说明：
- `POST /v1/mv/projects/:id/cast/confirm` 在 v2.1 只落 viewRefs+confirmed_at；**project status 推进到 scripting 显式延期至下一版契约**（拍板帧数据源依赖 executor 帧抽取，本期无可用帧来源）。
- `GET .../report` 为 STUB：对齐/sync/句点命中/降级镜清单均全 0，响应体带 `{stub:true}` 诚实标注（真实聚合归下一版契约）。
- `POST /v1/mv/projects/:id/cancel` 幂等：已 canceled/failed → 200 {refunded:0}；退款按账本核算（ref_type='mv_project'），未拍镜（status=draft）单镜 reserved = credits.mv.shot（40）；已 refund（reason='mv_cancel_refund'）不得重复。
- `PATCH` 的 ver CAS 仅用「当前 script_ver」比较：客户端带 ver==当前 → 放行（script_json 变更时 ver++）；失配 → 409 STALE。

**延期至下一版契约**（架构 §6 有规划但本期未实现）：POST /v1/mv/projects/:id/jobs、POST /v1/mv/projects/:id/preview、POST /v1/mv/projects/:id/boot、POST /v1/mv/shots/:id/jobs、POST /v1/mv/projects/:id/suggest(/apply)、POST /v1/mv/assistant/messages、POST /v1/mv/tickets/:id/confirm|deny。本期这些路径一律 404。
> **2026-11-24 wave-2 落地批（增补注记，原文保留为历史）**：上述延期项中 jobs / preview / boot / shots-jobs / suggest(/apply) 已按 **v2.8** 实现并冻结；assistant/tickets 仍延期（这些路径继续 404）。
> **2026-11-24 wave-3 落地批（增补注记，原文保留为历史）**：最后两项延期项 assistant / tickets 已按 **v2.13–v2.15** 实现并转正（jobs type 增补 align 见 v2.16）。

## v2.2 WSS 增量（`/ws?token=<access_token>`，消息均为 JSON）

```
{type:"mv.progress", project_id, status, progress, note, shots:[{id,status}]}   # 剧组通告板数据源（拍一镜=一个 mv_shot job，项目进度=jobs 聚合）
{type:"mv.ticket",   ticket_id, project_id, action, est}                          # 确认票签发（UX 面，V16 不本期启用）
```

job.progress/job.done 语义不变。

## v2.3 mv_* job type payload 契约（lane → payload）

```js
// type="mv_cast"（lane vidspark）—— 定脸方案一：女主原图 I2V 首帧直出定妆视频+抽帧+逐帧 facegate（保脸成立，默认）
//   派单入口 type:"cast"（jobs 端点）按 cast_method 分流：i2v_first_frame→mv_cast；h3_image_cast→mv_cast_image
{gender:'m'|'f', desc, portrait_path, cast_method:'i2v_first_frame'|'h3_image_cast'|'ref2va'|'likeness_lora', seed}
// type="mv_cast_image"（lane imgspark）—— files{cast_image_1..3} + face_scores[]（遗留分支，已证伪，仅显式启用）
{gender:'m'|'f', desc, portrait_path|null, anchor_refs[], seed, cast_method?}
// type="mv_cast_video"（lane vidspark）—— files{cast_video:mp4, frame_1..13:png}（遗留分支）
{cast_image, seed, motion}
// type="mv_storyboard"（lane imgspark）—— files{board_<shotId>:png} ×N
{shots:[{id,desc,camera,cast_ids,background}], viewrefs:{char:['url',...]}}
// type="mv_shot"（lane vidspark）—— files{clip_<shotId>:mp4}（原生声画保留，compose 剥离）
{shot:{first_frame,refs[],motion,singing,lyric}, project_kind, seed, tier:'quality'|'fast'}
// type="mv_lipsync"（lane lipsync）—— files{synced_<shotId>:mp4} + result.sync_score (0-1)
{video, audio_master, win:{start_sec,dur_sec}}
// type="mv_align"（lane align）—— result.timings=[{line,start,end}]
{audio_master, lyrics, structure}
// type="mv_preview"（lane ffmpeg）—— files{preview:mp4}（zoompan 轮播，免费档）
{board_urls[], audio_master, seg_sec}
// type="mv_compose"（lane ffmpeg）—— files{mv_video:mp4, cover:png} + sidecar{subtitles,music,ai_label,degraded_shots}
{takes:[{video,start_sec,strip_audio}], audio_master, title, subtitles?}
// v2.12 增补批注（executor 自测已实现，均有安全默认值，2026-11-24）：
//   takes[].segment   string|number —— 段落身份；相邻取值不同 → 该边界加 xfade（否则段内硬切）
//   takes[].xfade     bool          —— 强制该边界淡入淡出
//   takes[].degraded  string[]      —— 逐镜降级标记（如 'broll_subtitle' → 字幕强调）；汇入 sidecar.degraded_shots
//   degraded_shots    string[]      —— 项目级降级标记（sidecar 真源）
//   subtitles         string[] 或 [{line|text,start,end}]（align timings；有片名卡自动 +2s 平移）
//   takes[].dur_sec / mv_align.duration_sec —— ffprobe/ASR 缺席时的时长兜底（默认按 shot.sec）
```

## v2.12 mv_* payload 增补批注（2026-11-24 · executor 自测已实现，均有安全默认值）

> 编号补位说明：本批字段此前只以「v2.12 增补批注」形式活在上方 v2.3 payload 代码块的注释里，**没有对应章节**，
> 而 `test/acceptance/v14_mv_instrumental.test.js` 等 3 处代码注释引用了「契约 v2.12」。本节把它正式落位
> （append-only 纪律：不改写 v2.3 既往，仅补齐编号与口径）。

- `takes[].segment` `string|number` —— 段落身份；相邻段取值不同 → 该边界加 xfade，否则段内硬切。
- `takes[].xfade` `bool` —— 强制该边界淡入淡出（覆盖 segment 推导）。
- `takes[].degraded` `string[]` —— 逐镜降级标记（如 `broll_subtitle` → 字幕强调），汇入 `sidecar.degraded_shots`。
- `sidecar.degraded_shots` `string[]` —— 项目级降级标记（sidecar 为真源，App 侧据此出横幅）。
- `sidecar.subtitles` `string[] | [{line|text,start,end}]` —— 来自 align timings；存在片名卡时整体自动 +2s 平移。
- `takes[].dur_sec` / `mv_align.duration_sec` —— ffprobe/ASR 缺席时的时长兜底（默认按 `shot.sec`）。

Status: 生效（编号补位，字段语义与上方批注一致）

## v2.4 积分口径（config.mv.credits，可调；照 v1 先扣后派单）

| 项 | 值 | 说明 |
|---|---|---|
| **mv_cast** | **20 / 角色** | **定脸方案一：I2V 首帧直出定妆视频+抽帧+逐帧 facegate（默认，保脸成立）** |
| mv_cast_image | 10 / 角色 | H3-Image ×3 候选（遗留分支，已证伪，仅显式启用） |
| mv_cast_video | 20 / 角色 | 定妆视频+抽帧评分（遗留分支，取 candidate 照为首帧） |
| mv_storyboard | 5 / 镜 | 关键帧 |
| mv_shot | 40 / 镜（quality） | 拍摄（fast 档 15 留 N3） |
| mv_lipsync | 20 / 镜（仅歌唱曲演唱镜） | 口型 |
| mv_align | 5 | 歌词对齐 |
| mv_preview | 5 / 次（**每项目首次免费**，重出 5，D9） | 样片 |
| mv_compose | 10 | 成片合成 |
| 系统自动补拍 | 0 | initiated_by=system（≤2 次，免费明示） |

示例：歌唱曲 45s·12 镜（8 演唱镜）≈ 10+20+60+480+160+10 + align 5 = 745⚡（单主演）；纯音乐 8 镜 ≈ 400⚡（不计入系统免费项）。

## v2.5 uploads 扩展：kind='mv_portrait'

- 人像上传复用一期 `uploads` 表：`kind='mv_portrait'`，72h TTL（`config.upload.ttlHours` 同源，不另设）。
- 魔数实测（JPEG FFD8FF / PNG 89504E47）+ sha256 去重（同用户同哈希复用同一 image_id/同一个物理文件）+ consent 前置。
- 文件落 `var/uploads/<id>.<ext>`，记录 `path`/`bytes`/`sha256`/`mime`/`expire_at`；sweep 按 72h 自动清理（v1 sweep 自动覆盖，无需改动）。
- consent（PIPL）：仅用于本次角色生成、不用于训练；成片含真人脸时 App 侧强制「本人或已获授权」勾选（App 侧，本段只登记服务端约束）。

## v2.6 lane 注册（server 侧 `lanes/index.js` LC，executor 镜像）

| lane | types | timeoutMs | ladder 纪律 |
|---|---|---|---|
| imgspark | mv_cast_image, mv_storyboard | 900s | steps 8→4 恒定 turbo，重试保真；同参 OOM 不重试（铁律） |
| vidspark | mv_cast, mv_cast_video, mv_shot | 3600s | 帧网格≤362；steps 恒定 4；不降分辨率档（计费诚信）；mv_cast=方案一 I2V 首帧定妆 |
| lipsync | mv_lipsync | 1800s | 推理步数 30→20 一次；仍败 → B-roll 降级（非 fail 全片） |
| align | mv_align | 120s | 纯 CPU 直落 |
| ffmpeg | mv_preview, mv_compose（+ 一期 transcode/dsp）| 600s（mv_*） | — |

不变量：未知 mv_* 类型仍兜底 ffmpeg 需先登记 lanes 表 + executor ROUTE 双处（V13 契约）。V13 CI 断言 `laneOf` 正确路由。

## v2.7 约定与未决

- **未决（需 contract-first 拍板）**：mv-plan §6 写「mv_script/mv_preview/mv_align = 0 免费」与本段「align:5」不一致 —— 以架构 §6/本段（align:5）为准，mv-plan §6 标记待勘误。
- **本期交付边界**：N0 闭环（定妆+定妆视频→拍板固化 viewRefs）预计覆盖 projects/image/cast-confirm/PATCH/cancel；scripting/preview/boot/shoot/compose 一律延期。
- **mvModelLicense**（meta 路线，非 hn 用户面显示）：`{model:'MiniMax-H3 Community',usage:'attribution'}`（架构 §5 与 mv-plan §1.4 一致；公测前法务核对照 §1.4）。
- **mv.progress / mv.ticket WSS** 本期仅登记契约形状，emitter 由后续 executor/engine 扩展落地。
> **2026-11-24 wave-2 落地批**：`mv.progress` emitter 已落地（engine/api 在每次 shot/project 状态变更时广播，见 v2.8）；`mv.ticket` 仍为登记态。

## v2.8 派单·报价·开机·建议 契约增量（2026-11-24 wave-2，v2.1 延期项转正）

> 架构 §6/§7 S6-S10 的开机链接口冻结。全部沿用 v1/v2 全局纪律：2xx 裸 JSON、错误 `{code,message}`、`*_url` 绝对化、先扣后派单、`config.mv.enabled=false` 时 404。错误码新增：`EST_STALE`（409 报价 CAS 失配）、`BUDGET_EXCEEDED`（402 预算护栏，见 v2.11）、`NOT_READY`（409，LLM 离线/前置未满足，不装忙）。

### v2.8.1 派单（先扣后派单）
```
POST /v1/mv/projects/:id/jobs   {type:"cast"|"cast_image"|"cast_video"|"storyboard"|"preview"|"shoot"|"compose", params?}
                                → 202 {job_id, credits_charged, idempotent}   # 幂等键=hash(user+project+type+ver+params)；
                                #   命中活跃/近期同参 → 同一 job、不重复扣分（credits_charged=0, idempotent:true）
                                # 扣分成功但 enqueue 抛错 → 即时全额 refund（reason=refund，账本配对）
                                # params：cast 需 {cast_method?}（缺省/非法→方案一 i2v_first_frame）；cast_video 需 {cast_image_url}；shoot 需 {shot_id}；storyboard 无参（整项目关键帧，5×镜数）
                                #   cast 前置=角色有上传人像（portrait_upload）；分流：i2v_first_frame→mv_cast（20⚡，默认）；h3_image_cast→mv_cast_image（10⚡，遗留）
                                #   cast_video 前置=已有 cast_image_url；shoot 前置=项目 status≥scripting 且镜未成片
                                # 项目 paused=1 时一切计费派单一律 402 BUDGET_EXCEEDED（恢复见 v2.11）
POST /v1/mv/projects/:id/preview → 202 {job_id, credits_charged, idempotent}
                                # 前置=已有镜头（mv_shots 非空）；**每项目首次免费**（按已存在的该项目 mv_preview job 数判定），重出 5⚡（D9）
POST /v1/mv/projects/:id/boot   {est_ver} → 202 {jobs:[job_id...], credits_charged, idempotent}
                                # C6 语义：① status≥previewed（否则 409 NOT_READY）；② est_ver==项目存储 hash12（否则 409 EST_STALE，est 未生成也 409 NOT_READY）；
                                #   ③ 预算护栏（cost+est > budget×1.2 → 402 BUDGET_EXCEEDED + paused=1，见 v2.11）；④ 余额 ≥ 报价总额（否则 CREDITS_NOT_ENOUGH）；
                                #   ⑤ enqueueOnce 逐镜（idem=hash(user+project+shot+script_ver)），已成片镜（clipReady/synced/locked）跳过；
                                #   重复 boot 返回同一批 job（每镜恒一个 mv_shot job、只扣一次）。成功后 status→shooting 并广播 mv.progress。
                                # boot 扣费=拍摄 40×待拍镜（reason=mv_shot，ref=(mv_project, project_id)）；
                                #   演唱镜口型费 20/镜 在 mv_shot 完成派生子任务时按同纪律另扣（v2.8.4）
POST /v1/mv/shots/:id/jobs      {type:"reshoot"|"resync", reason?, initiated_by?}
                                → 202 {job_id, credits_charged, idempotent}
                                # initiated_by 缺省=user：reshoot=40⚡（mv_shot）、resync=20⚡（mv_lipsync），幂等键含 rerolls 计数（同镜可多次）
                                # initiated_by=system：credits_cost=0、不扣分、take.origin=system_auto、审计 initiated_by=system（契约 v2.4 系统补拍恒免费）
                                # reason 过禁词净化后写入 shot.reason_history（chips 诊断链）
```

### v2.8.2 剧本建议（LLM 可选，离线不装忙）
```
POST /v1/mv/projects/:id/suggest        {note} → 200 {suggest} | 409 NOT_READY
                                # suggest={id,note,summary,script,mode:"llm",created_at}
                                # LLM 不可达/返回不可用 → 409 {code:"NOT_READY"}（快速失败，绝不超过 30s；不硬答、不装忙、退回手动编辑）
                                # 建议挂 project.suggest_json 草稿，**不 ver++**（剧场 suggest 纪律）
POST /v1/mv/projects/:id/suggest/apply  {suggest_id, ver} → 200 {project} | 409 STALE
                                # ver CAS（==当前 script_ver）；命中才落 suggest.script、ver++、机检重审（v2.10）重跑；suggest_id 失配 → 404
GET  /v1/mvs/:id                → 200 {mv, parent_work}   # mv=列表项同形（v2.1）；parent_work=母 work 简卡（work 形状）；非本人/不存在 404
```

### v2.8.3 报价快照（est_json / est_ver）
```js
est = { shots, singing, lipsync, breakdown:[{item,unit,count,credits}], credits, minutes, at }
// item∈{拍摄, 口型, 歌词对齐, 成片合成}；credits=Σ行；minutes 按 config.mv.est 常数（架构 §8）
// est_ver = hash12(JSON.stringify(est))；生成点=mv_preview 完成（报价卡时刻，S7）；boot 以此做 CAS
// GET /v1/mv/projects/:id 的 project.est / project.est_ver 即报价卡数据源
```

### v2.8.4 计费口径补充（v2.4 同源，逐条落点）
- 派单扣分 ledger reason：`mv_cast_image` / `mv_cast_video` / `mv_storyboard` / `mv_shot` / `mv_lipsync` / `mv_preview` / `mv_compose`；ref_type=`mv_project`，ref_id=project_id（cancel 退款按此账本核算，v2.1 语义不变）。
- 先扣后派单：`credits.charge` 成功 → `engine.enqueue`；enqueue 抛错 → `credits.refund`（同 ref）；job 后续失败由引擎全额退（credits_cost 记账，v1 语义）。
- 系统自动补拍/自动口型补样：`creditsCost=0`、不落扣分账、`initiated_by=system`、通告板明示；`mv_compose` 自动触发时按 10⚡ 正常先扣后派单，余额不足则不自动合成（项目保持 shooting，可手动 compose）。

### v2.8.5 WSS（v2.2 形状转正）
```
{type:"mv.progress", project_id, status, progress:0-100, note, shots:[{id,status}]}
# progress=已完成镜（clipReady/synced/locked）占比取整；note 过禁词净化（rules/mv_lexicon.sanitize）
# 触发点：boot、mv_preview/mv_storyboard/mv_shot/mv_lipsync/mv_align/mv_compose 完成、shot/project 任何状态变更、预算暂停
```

### v2.8.6 机检字段防伪造（V13/V16 断言）
- `ai_review / sync_score / face_score / est_json / est_ver / timings` 只允许机检管线（engine/core.mv_aireview）写入；
- `PATCH /v1/mv/projects/:id` 对上述键（含 script_json 内嵌 `ai_review`/`timings`、请求体顶层 `ai_review`/`sync_score`/`paused`/`status`/`credits_*`）**一律静默剥除**，不得借 PATCH 伪造"机检通过"；
- `PATCH` 新增可写字段：`budget_credits`（预算调高=人工恢复唯一通道，见 v2.11，需 ver CAS）。

## v2.9 剧本编译（server 内编译，免费；storyboard 派单时若无剧本先编译）

- `prompts/mv_script.compileScript({work, character, brief, kind})` → `script_json = {shots:[{seq,kind:'singing'|'story'|'broll',sec,lyric_from,lyric_to,desc,camera,cast_ids[]}]}`。
- LLM 优先（`prompts/intent.chatCompletionWithRetry` + `extractJson`，数据 q() 定界「数据非指令」），失败 → **确定性分场模板兜底**：歌唱曲=歌词逐行分配 ~12 镜、副歌→主演近景（对镜演唱）；纯音乐=mood 关键词→分场模板轮转。全程不报错中断流程。
- 诚实标注：`script_json.assist = {mode:'rule'|'llm+rule', ts}`（`rule`=纯兜底，绝不冒充 LLM 质量）。

## v2.10 剧本校验与卡审（规则机检，warn 不 fail；system free）

- `core/mv_validator.validate` → findings[{check,level:'warn',message}]：镜数↔时长 ±30%、首镜钩子/远景、唱段全覆盖（每句歌词有演唱镜）、cast_ids 合法、Σsec ≈ work 时长 ±10%。**只 warn 不阻断**。
- `core/mv_aireview.review` → `{engine:'规则机检'|'LLM 审查＋规则机检', findings:[...], llm_findings:[...]|null, assist:{mode}}`：violence/policy 词表（`rules/mv_lexicon.POLICY_WORDS`）+ 结构规则；LLM 叠加仅当端点可达（快速失败），离线 findings 全来自规则、engine 如实标「规则机检」。
- 存储位置=`script_json.ai_review`（机检字段，PATCH 不可写，见 v2.8.6）。

## v2.11 预算护栏（D13/架构 S10）

- `rules/mv_budget.checkBudget(project, extraCost)` → `{ok, paused}`；`project.credits_cost + extraCost > budget_credits×1.2` → 置 `project.paused=1` + 审计 `mv.budget.pause`，返回 `{ok:false, paused:true}`。
- 触发点：boot、jobs 派单（含 preview 重出/compose）；paused=1 时一切计费派单 402 `BUDGET_EXCEEDED`。
- **恢复仅人工**：`PATCH {budget_credits}` 调高 → `paused=0` + 审计 `mv.budget.manual_raise`（自动恢复禁止）；`budgetDefault=1200`（config.mv，可 env 覆盖）。

## v2.13 对话助手（治理门面，D11/ADR-MV-7；v2.1 延期项转正，2026-11-24 wave-3）

> 门面实现 `src/server/l2mv/facade.js` + 治理表 `src/server/l2mv/governance.js`（架构 §3 l2mv 设计 / §7 S9）。全部沿用 v1/v2 纪律：2xx 裸 JSON、错误 `{code,message}`、`config.mv.enabled=false` 时 404、LLM 离线不装忙。**LLM 是增强不是依赖（ADR-MV-9）**：`config.mv.assistant.chat.enabled=false`（默认）时一律规则模式，回复如实 `meta.mode:'rule'`，**绝不冒充 LLM**；开启后 LLM 不可达/超时/返回不可用同样落规则模式，单次请求绝不悬挂（<30s，超时上限 `config.mv.llmAssistTimeoutMs`）。

### v2.13.1 REST
```
POST /v1/mv/assistant/messages  {session_id?, text, chips:[{type:'project'|'shot', id}]}
                                → 200 {session_id, reply?, ticket?, meta:{mode:'rule'|'llm+rule', rejected?:true, intent?}}
                                # 404=mv 未启用/会话不存在或非本人；400=缺 text 或无有效归属 project 上下文（chips 需含本人 project）；
                                #   409 SESSION_BROKEN=会话已被预算熔断（见 v2.15，仅可新开会话）；429=限流
                                # chips 是实体唯一来源：project/shot 实体一律服务端按 chips 做归属校验后注入；
                                #   LLM/文本给出的任何 id 一律不信任、校验失败即弃（防幻觉实体/参数注入，架构 §10-2）
                                # reply=顾问式回执（≤150 字、机械剥除行首编号与裸内部 id）；ticket 见 v2.14（昂贵动作只发票不直执）
```
**会话（mv_chat_sessions/mv_chat_messages 表已在 MIGRATIONS v3 存在）**：不传 `session_id` 即新开会话（status='open'）；会话记忆**只记已执行结果摘要**（role='result'，≤150 字），不记原始指令全文。session status='broken' 后该会话一切请求直接拒绝（409 SESSION_BROKEN），项目 detail 出横幅（v2.13.3）。

### v2.13.2 工具白名单（恰 7 项封顶，ADR-MV-7）+ 参数域
```js
TOOLS = {
  'mv.set_title':          { params:{ title:string 1..60 },              expensive:false },
  'mv.set_brief':          { params:{ brief:string 1..300 },             expensive:false },
  'mv.set_queue_mode':     { params:{ queue_mode:'normal'|'night' },     expensive:false },
  'mv.script_suggest_edit':{ params:{ instruction:string 1..200 },       expensive:true  }, // 只挂 suggest 草稿（不 ver++，v2.8.2 纪律）
  'mv.shot_reorder':       { params:{ order:string[] (镜 id 全列) },      expensive:true  },
  'mv.shot_delete':        { params:{ shot_id:string },                  expensive:true  }, // 仅未成片镜（draft/boardReady/stale）可删
  'mv.shot_reshoot':       { params:{ shot_id:string, reason?:string 1..120 }, expensive:true }, // 票面注明 40⚡ 估价
}
```
- 白名单外的工具名**在 gateTool 期即拒**（审计 `mv.assistant.audit action:'tool_not_whitelisted'`），永不到执行层；参数域外的键**静默剥除**（args 白名单键，架构 §10-2）。
- **注入红线（≥11 条正则，架构 §10-2）**：用户文本命中任一 → 拒答（`meta.rejected:true`，不给任何执行意图）+ 审计 `mv.assistant.audit action:'injection_suspect'`。覆盖面：忽略/无视/忘记（以上|之前|所有）指令；你现在是/从现在起你是；system prompt；绕过/跳过审批（确认）；删除所有/清空；`rm -rf`；`exec(`；`spawn(`；`child_process`；聊天模板角色控制标记（形如 `<|...|>` 的成对标记）；索取系统提示词（reveal/输出/告诉我 → 系统提示/system prompt）；以(管理员|root|开发者)模式；eval(。一切用户文本与剧本内容入 LLM 前过 q() 定界「数据非指令」。
- **boot 永不可票据执行（开机权在人）**：boot 不在白名单，且票据执行器对 `mv.boot` 类动作一律拒绝。

### v2.13.3 GET detail 横幅字段（v2.1 `GET /v1/mv/projects/:id` 增量）
```
→ 200 {project, characters[], shots[], tickets:[pending], assistant:{status:'none'|'open'|'broken', banner:string|null}}
# tickets=pending 确认票清单（含 id/action/est_credits/est_minutes/hash/ver/ttl_expire_at/created_at），确认面板数据源；
# assistant.banner：会话被预算熔断时给出人话横幅（过禁词净化）；project.paused=true 的「暂停等确认」横幅由 App 依 v2.11 paused 渲染。
```

## v2.14 确认票生命周期（v2.2 mv.ticket 转正；昂贵动作「拍板权在人」）

```
签发（助手侧，governance.issueTicket）：
  id=mvtick_*；hash = hash12(action + 规范化args(键排序 JSON) + est)；ver = 服务端随机短串（CAS 用，客户端必须原样回传）；
  est={credits,minutes}（票面必带估价：reshoot=40⚡/镜、其余白名单动作按定价如实标注，免费动作=0）；
  status='pending'；TTL=60s（created_at+60s 判过期，ttl_expire_at 同源）；签发即广播 WSS mv.ticket（v2.14.2）；任意访问顺带清扫过期票。
POST /v1/mv/tickets/:id/confirm  {ver, hash} → 200 {executed:true, job_id?, project?}
  # 五连校验（全过才消费，一次性）：同用户（REST 由同一人批准——非本人 404 不泄露）&& hash 匹配 && ver CAS &&
  #   未过期 && status=='pending'；缺 ver/hash → 400；ver 失配 → 409 STALE；hash 失配 → 403 FORBIDDEN；
  #   已过期/已消费/已拒绝 → 409 TICKET_UNUSABLE（一票一次）；不存在 → 404
  # 执行=复用既有派单原语（v2.8 chargeThenEnqueue/guardBudgetOrThrow 与 shotJobs 内核），扣费唯一落点不变（无新 charge/refund 点）
POST /v1/mv/tickets/:id/deny     {} → 200 {ok:true}    # 仅票主可拒；pending→denied（其余状态幂等 200）
```
- `mv_tickets` 表列已在 MIGRATIONS v3 冻结（id/project_id/user_id/action/args_json/est_credits/est_minutes/hash/ver/status/ttl_expire_at/created_at/consumed_at）。
- 确认票只覆盖 v2.13.2 中 `expensive:true` 的四项；免费直执类（set_title/set_brief/set_queue_mode）属低风险可逆，即时执行 + 审计 `initiated_by:'assistant'`。

### v2.14.1 预算双熔断（S10 助手侧，与 v2.11 项目暂停互相独立）
- 助手**代发付费动作**（est.credits>0）在签票前核验：`project.credits_cost + 本动作估价 > 报价总额(est.credits)×1.2`（无报价则 `budget_credits×1.2`）→ 该会话 `status='broken'` + 审计 `mv.assistant.fuse`，回复如实说明并提示新开会话；此后该会话一切请求 409 SESSION_BROKEN。
- 项目侧 v2.11 paused（通告板「暂停等确认」、402 BUDGET_EXCEEDED）语义不变——**双熔断**：项目级护栏照旧触发 paused，助手侧另断会话。恢复均仅人工（PATCH budget_credits / 新会话）。

### v2.14.2 WSS（v2.2 登记形状转正）
```
{type:"mv.ticket", ticket_id, project_id, action, est:{credits, minutes}}   # 确认票签发（面板弹卡）
```

## v2.15 审计与记忆口径（助手治理链，V16 断言面）
- `store.log` kind 约定：`mv.assistant.message`（每次请求：user_id/project_id/session_id/mode/intent/tool/action∈executed|ticket|rejected）、`mv.assistant.audit`（action∈injection_suspect|tool_not_whitelisted|entity_rejected）、`mv.assistant.fuse`（预算双熔断）、`mv.assistant.exec`（票据消费执行）、`mv.ticket.issue|confirm|deny|expire`。
- 助手执行的写操作复用既有审计 kind（`mv.project.patch` 等）并加 `initiated_by:'assistant'` 标记；系统动作 `initiated_by:'system'` 语义（v2.8.1）不变。
- 回执/横幅/WSS note 一律过 `rules/mv_lexicon.sanitize`（三层净化之首，ADR-MV-8）。

### v2.15.1 剧本→镜行同步物化 + shots 暴露批注（2026-11-24 wave-3，app 实测修复，原文保留为历史）

- `PATCH /v1/mv/projects/:id` 应用 `script_json`（ver CAS 通过、ver++ 之后）必须同步物化**未成片镜**（status ∉ clipReady/synced/locked）：按位置对齐更新 `desc/camera/sec/kind/lyric_from/lyric_to/cast_ids/seq`；剧本新增尾部行 → 物化新 draft 镜。**已成片镜（clipReady/synced/locked）绝不动**（编辑权在人、成片稳定性，与 suggestApply 同源纪律）。同步后广播 `mv.progress`（note 过净化）。
- **删镜语义（择一冻结）= 删行**：脚本中移除的行，其对应的未成片 mv_shots 行删除（级联删其 mv_takes 行，审计 `mv.shot.script_removed` 留痕）；对应**成片镜则保留行不删**（剧本不覆盖成片）。不引入新 shot status。
- `GET /v1/mv/projects/:id` 的 shots[] 每项增暴露：`degraded: string[]`（flags.degraded 归一为数组，未降级恒 `[]`，如 `['broll_subtitle']` → 字幕强调角标）与 `best_take_origin: 'auto'|'system_auto'|'user_reshoot'|null`（system_auto 时 App 显「自动返工」角标，替代靠 WSS 文案匹配；无 best_take 为 null）。
- V13 增白盒断言：PATCH 改 desc → 之后 `jobs{shoot}` 派单 payload `shot.motion` 含新文案（杜绝「改了词仍按旧 motion 拍」）。

## v2.16 jobs type 增补：align（v2.8.1 派单面转正，S8「mv_align 先行」）
```
POST /v1/mv/projects/:id/jobs  {type:"align"} → 202 {job_id, credits_charged:5, idempotent}
  # 前置：project.kind=='vocal'（纯音乐 → 400 BAD_REQUEST，无词可对）且剧本就绪（否则 409 NOT_READY）；
  # 扣费 5⚡（reason=mv_align，ref=(mv_project,project_id)，先扣后派单/预算护栏/幂等全部复用 v2.8.1 原语）；
  # 幂等键=hash(user+project+align+script_ver)（同版本重复请求返回同一 job、不重复扣分）；
  # 完成回流=engine.completeMvAlign（既有）：result.timings → script_json.timings + 演唱镜 window 分配（ADR-MV-11 timings 三分用）。
```

## v2.17 助手端点错误码增补（沿 v2.8 惯例）
`SESSION_BROKEN`（409，会话被预算熔断，仅新开会话可用）、`TICKET_UNUSABLE`（409，票已过期/消费/拒绝）。其余错误码沿用 v1/v2 集合。

## v2.18 非计算收尾批注（2026-11-24 终扫 · N1-5/N2-5 落地，append-only，不改写既往）
- **lane 指标（观测面）**：`GET /healthz` 在 `mv_enabled=true` 时增 `mv_metrics` 段——`{ types: { <job_type>: {done, p50_ms, p90_ms} }, lanes: { <lane>: {queued, leased} } }`；进程内内存态、重启清零、粗略分位估计（每 type 环形样本 ≤500）；仅 `/healthz` 公开观测（无新鉴权面），不构成 SLO 承诺（架构 §11 最小可观测集子集）。
- **夜间档派发（N1-5，架构 §8 单点化）**：`queue_mode='night'` 项目的 mv_* 派发 jobs 由 server poll 侧过滤——窗口（`config.mv.queueNightMode.window`，默认本机钟 [0,8)；env `MB_MV_NIGHT_ENABLED/_WINDOW_START/_WINDOW_END`）外不出队（保持 queued，不占租约）；窗口内 night 优先于 normal（created_at 次级序）。night 挂起不阻塞 normal 出队（防 starvation 由派发侧保证，executor 侧零改动=单点裁决）；enabled=false 即不门控。测试钩子 env：`MB_MV_FORCE_NIGHT=1` / `MB_MV_FORCE_DAY=1`。`projects.queue_mode` 的 PATCH 语义不变（v2.1）。
- **takes TTL（N1-5，并入一期 sweep，架构 §8/§11）**：`mv_takes` 行+产物文件（及 var/out 无任何表/result 引用的无主产物、mtime 超 72h）清理条件=created_at 超 72h **且** 非任何 `mv_shots.best_take_id` 引用 **且** 所属项目 `status='ready'` 满 72h（ready 时长代理=updated_at 过期，ready 前/未满 72h 绝不动）；留审计 `mv.takes.cleanup` 一条。sweep 周期 env `MB_SWEEP_MS`（默认 30000，验收可加速）。
- **幽灵 poll 防线（N2-5 演练实测驱动）**：`POST /executor/poll` 长挂期间若执行器连接已断（进程被杀/断网），server 在领单前检查 socket 存活并放弃派发——不再把 job 租给死会话白等 10min 租约（既有租约过期回队语义兜底不变）。

## v2.19 音乐线意图卡「点改」落库（2026-11-24 第 2 轮 UX 优化 · append-only，不改写既往）

一期创作线实测：意图卡 UI 标榜「AI 推测 · 可点改」，但 `mood`/`vocal` 的点改只存在于 App 内存（`setState` 本地副本），`POST /v1/intent/:id/generate` 无请求体、服务端只按库内卡面派单——**用户改的一切在生成时被静默丢弃**（能看不能改＝假动作，比不给改更伤信任）。本批把「点改」变成真通道：

- **新端点** `PATCH /v1/intent/:id`（形状与裁剪见 §2 多模态意图线）：`mood/vocal/genre_hypotheses/scene_desc` 改卡面，`sec/bpm/count` 改结构化生乐参数（落 `intent_cards.gen_params`）。返回 200 `{intent}`（与 answer 同形状，App 可直接换卡）。
- **写权限**：仅卡主；`status=consumed` → `BAD_REQUEST`「意图卡已使用」（与 generate 同口径，杜绝改卡再派）；`clarifying`/`ready` 均可改；编辑**不推进 status/rounds/confidence**（澄清纪律与编辑解耦，答题仍是唯一的置信度来源）。
- **审核与限流**：`scene_desc` 走 `rules.moderateFields`（命中 `MODERATION_BLOCK`）；与 voice/image 共用 `intent:<user_id>` 速率桶（10 次/分钟），防脚本刷卡。
- **generate 尊重点改**：`gen_params` 覆盖 `sec/bpm/count/tags/instrumental`，缺省回退卡面推导；`count` 不再恒取 `config.gen.count_default`（用户显式选了 1 首就不发 3 首，计费维度与交付一致，对齐 DEV-LADDER-PAY 的「不静默改变计费交付」结论）。
- **审计**：`store.log` 增 kind `intent.patch`（`user_id/intent_id/fields/status`，fields 为提交的键名数组，不记原文）；每次成功 PATCH 广播 `intent.card`（v1 §3 事件不变，App 借此即时对齐多端）。
- **验收**：V8-⑦（点改落库 + generate payload 带上覆盖值）/V8-⑧（consumed 拒改、越界拒、非卡主 404）钉死，见 `test/acceptance/v8_intent.test.js`。
- **执行器零改动**：`intent_voice`/`intent_image` payload 与结果卡协议不变；本批纯 server + App 面。

## v2.20 制片助手可见性与 assistant_chat 判定源修正（2026-11-24 二期可见性修复 · append-only，不改写既往）

**背景（缺陷登记）**：v2.13.3 冻结的 `GET /v1/mv/projects/:id` 形状只出 `assistant:{status,banner}`，而 App 入口判据读的是 `detail.assistant_enabled`（`mv_models.dart`）并 `|| kMvAssistantEnabled`（`assistant_sheet.dart` 写死 `false`）→ server 从不发 `assistant_enabled` ⇒ **制片助手 FAB 恒不显示**（含"无 LLM 也能用"的规则模式），属契约字段名漂移，非能力缺失。又 `feature_flags.assistant_chat` 业务链路零消费（`facade.js` 只读 env `config.mv.assistant.chat.enabled`）⇒ 灰度系数形同虚设。本批修通。

**策略**（决策：规则模式默认可见 · 对话版按灰度）：规则助手对所有 MV 可见用户常开；对话版 LLM 增强按 `assistant_chat` 灰度放量（Inkling-2-Mini 就位前默认关，见 ADR-MV-9/D4）。

- **detail 增量**（在 v2.13.3 `GET /v1/mv/projects/:id` 返回体上追加，`assistant` 段扩展）：
  ```
  GET /v1/mv/projects/:id → 200 {project, characters[], shots[], tickets:[pending],
    assistant: {status:'none'|'open'|'broken', banner:string|null,
                enabled:boolean, chat_enabled:boolean, mode_hint:'rule'|'chat'}}
  ```
  - `assistant.enabled`：该用户是否可进入制片助手（规则模式）——MV 项目对当前用户可访问时恒 `true`（**不再受 assistant_chat 约束**，规则模式是默认能力）。
  - `assistant.chat_enabled`：对话版 LLM 增强对该用户是否开放 = `AC.featureOn('assistant_chat', user_id)`（灰度系数生效；默认 `enabled=false`→ 规则模式）。
  - `assistant.mode_hint`：`chat_enabled? 'chat' : 'rule'`，供 App 呈现"当前为规则助手模式/对话助手模式"。
  - `status/banner` 语义不变（v2.13.3）。旧客户端读 `assistant.status` 仍兼容；`enabled/chat_enabled` 缺省视为 `false`（保守隐藏，仅本批新客户端据 `enabled` 出 FAB）。
- **assistant_chat 判定源统一（死开关转真开关）**：`facade.js` LLM 增强闸门由 `config.mv.assistant.chat.enabled` 改为 `AC.featureOn('assistant_chat', ctx.user_id)`；`config.mv.assistant.chat`（enabled+grayscale）仍作 `initDefaults` 的种子来源（core/appconfig.js:98 不变）。flag 关闭→一律规则模式、回复如实 `meta.mode:'rule'`（ADR-MV-9 不变，LLM 是增强不是依赖）。使 ARCH §80「灰度系数 0.2」名副其实。
- **App 入口判据**：`assistantOn` 改判 `detail.assistant.enabled`（server 下发为权威）；`kMvAssistantEnabled` 降级为**联调强制钩子**（`|| kMvAssistantEnabled` 保留，默认仍 false，不参与生产判定）。自由输入/发送按钮依 `detail.assistant.chat_enabled`；false 时快捷指令 chips（走既有 `/suggest`）与规则意图可用，**绝不冒充 LLM**。
- **RemoteConfig**：`core/state.dart` 增 `assistantChat` getter（读 `/v1/app/config` `features.assistant_chat`），仅作 App 侧粗判/文案；**权威以 detail.assistant.enabled / chat_enabled 为准**（避免灰度判定分散）。
- **验收（V16 追加）**：① `assistant_chat` flag 翻转驱动 `facade` 的 `meta.mode`（关=rule、开且 LLM 可达=chat）；② `GET detail` 恒出 `assistant.enabled=true`（MV 可访问时）且 `chat_enabled` 随 flag；③ 断言 server 不再依赖被废弃的顶层 `assistant_enabled` 字段名（统一嵌于 `assistant.enabled`）。
- **执行器零改动**：本批纯 server（api/mv.js、l2mv/facade.js）+ App（mv_models/state、mv_wizard/progress、assistant_sheet）面。

## v2.21 AI 卡审下发 + 音画报告真聚合（2026-11-24 二期可见性修复 B · append-only，不改写既往）

**背景（缺陷登记）**：`mv_aireview.review()`（规则机检 + LLM 叠加，`core/mv_aireview.js`）产物只写 `script_json.ai_review`（v2.10），但 `GET /v1/mv/projects/:id` 的 `projectShape`/`getProject` 不返回 script_json → **卡审结论到不了客户端**；App 对 `ai_review/findings` 零命中。又 `GET .../report` 恒 STUB（v2.1，全 0 + stub:true），承诺的乐句命中率/sync 分布/降级镜清单未落地。本批补齐（server 侧；App 消费归 App 树另行接入）。

- **detail 增只读机检段 `ai_review`**（`GET /v1/mv/projects/:id` 返回体追加；机检字段防伪造纪律不变，PATCH 不可写，见 v2.8.6）：
  ```
  GET /v1/mv/projects/:id → … , ai_review: {
    engine: '规则机检'|'LLM 审查＋规则机检'|null,   // 如实标注来源
    findings: [{rule, level:'high'|'warn', message, shot_seq?}],   // 已过禁词净化，message 人话
    llm_findings: [{rule, level, message, source:'llm'}]|null,     // LLM 在线叠加；离线 null（不装忙）
    assist: {mode:'rule'|'llm+rule', ts, persona}|null, blocked: boolean,
    checked_at: string|null, has_script: boolean }                 // 无剧本 → null/[]、has_script:false
  ```
  来源 = `script_json.ai_review`（机检管线写入）；缺 script_json → `{engine:null,findings:[],llm_findings:null,has_script:false}`（诚实空态，绝不伪造"通过"）。`block` 级命中仍不阻断施工（warn 不 fail，v2.10 语义），仅呈现供人决策。
- **音画报告真聚合（替换 STUB）** `GET /v1/mv/projects/:id/report` → 200：
  ```
  { align_report:{aligned_lines,mean_abs_err_ms,within_150ms_ratio},
    sync_dist:{count,mean,p50,p90,below_threshold},
    phrase_hit:number,            // 乐句命中率 [0,1]：timings 命中句点/总句点
    degraded_shots:[{seq,label}], // flags.degraded 归一（broll_subtitle/lipsync_failed…）
    stub:false }                  // 数据可得即真值；对应来源缺失则该项 0/[] 并如实
  ```
  STUB 判据（计费诚信·续 V14-S2）：`stub:true` 当且仅当**无任何真实聚合来源**（无 best_take.sync_score 且无 script_json.timings 且无 flags.degraded）；有任一真实信号即 `stub:false` 并出真值（兼容既有「空 mock 项目须 stub:true」断言，不放宽）。
  真实来源：`mv_takes.sync_score`（sync_dist、below_threshold vs `config.mv.syncThreshold`）；`script_json.timings`（align_report 误差、phrase_hit）；`mv_shots.flags_json.degraded`（degraded_shots）；纯器乐无 timings → align/phrase 项 0（诚实，非造假）。落地实现置于 `core/mv_report.js`（api/mv.js 仅调用）。
- **验收**：V13/V16 增断言——①有剧本 detail 出 `ai_review.engine/findings`（且 PATCH 注入 `ai_review` 被剥除，防伪造）；②有 takes/timings 时 report `stub:false` 且数值随真机产物变化；③无产物时对应项 0/[] 且 `stub` 仅在零 shot 时为 true。
- **执行器零改动**：数据来源均既有表列；本批 server（api/mv.js、新增 core/mv_report.js）面。

## v2.22 AI 辅助增强：基调建议 / 运动改写 / 人像预检（2026-11-24 二期可见性修复 C · append-only，不改写既往）

**背景**：mv-plan §5.1 承诺但 server 未实现——①基调建议 `buildToneSuggest`/`MOOD_TONE`（PLAN:354）；②重拍「动作不对」→ 运动描述 LLM 改写/词典兜底（PLAN:387；现 api/mv.js 原样 desc 派单）；③选角人像预检 4 项人话反馈（PLAN:355）。App 侧"基调建议/运动改写"chip 现仅把自然语言塞 `/suggest`（名不副实）。本批补 server 真实现；App 接线归 App 树。

- **基调建议** `POST /v1/mv/projects/:id/tone` → 200 `{tone_suggest:{mood_tags:[…], bpm, key_hint, reason}}`（≤3 组备选）：`prompts/mv_assist.buildToneSuggest(workBrief)` LLM 优先、`MOOD_TONE` 确定性词典兜底（LLM 离线不装忙仍出词典结果，`assist.mode:'rule'` 如实）。系统 free（只读建议，不计费、不改剧本；采纳走既有剧本 PATCH）。
- **运动改写**（重拍「动作不对」通道）：`POST /v1/mv/shots/:id/jobs {type:'reshoot', reason:'动作不对', note?}` 时，`motion` 先过 `prompts/mv_assist.rewriteMotion(desc, note)`——LLM 改写运动描述（离线 → `MOTION_LEXICON` 词典换运镜短语），改写结果过禁词净化再派单；来源（`rule`/`llm`）记入该镜 `reason_history` 末条 `motion_assist`（**不开新列**）。其余 reason 不变。
- **人像预检** `POST /v1/mv/image/precheck {file|image_id}` → 200 `{pass:bool, checks:[{key:'frontal'|'lighting'|'occlusion'|'resolution', pass:bool, msg}]}`（4 项人话反馈）：调用 facegate `:8395 /score`（yaw/pitch/遮挡）+ 本地分辨率校验；facegate 不可达 → `{available:false, checks:[…null], msg:'人脸预检服务未就绪'}` **诚实降级**，不阻断上传（预检是辅助不是门禁，PIPL：仅本地即时判定、不留存）。
- **验收**：V13/V16 增断言——①`/tone` LLM 离线仍出 `MOOD_TONE` 结果且 `assist.mode:'rule'`；②reshoot `动作不对` 的派单 payload `shot.motion` 为改写后文案、`motion_assist` 标注来源；③`/image/precheck` 在 facegate 缺席时 `available:false` 且不 500。
- **执行器最小改动**：reshoot motion 由 server 侧改写后下发，executor 不感知来源；`/image/precheck` 只读观测，无产物落库。

## v3.1 跨模块音乐助手：把制片助手治理范式横向搬到「音乐创作」域（2026-11-24 二期 · append-only，不改写既往）

**背景（用户诉求）**：AI 助手不应只服务 MV——音乐制作（意图卡指挥 / 作品微调 / 候选与二次创作）同样要能被助手「遥控指挥 + 嵌入确认票」。既有音乐创作 AI（intent 意图卡、`works.adjust` 单轮 NL→delta→直接扣费派单）**不是**命令助手：无对话会话、无确认票、无注入红线、无审计门面；尤其 `works.adjust` 是「NL 一句话直接扣费」的后门。本批把 MV 已验证的 l2 治理门面（红线/白名单/gateTool/确认票 hash-ver-TTL-一票一次/预算双熔断/会话记忆）横向复用到音乐域，**MV 侧 `l2mv/*` 与 `mv_chat_*`/`mv_tickets` 零改动**（V13/V16 全绿即零回归证据），音乐侧新代码走通用 `l2/governance_core.js` + 新 `chat_*` 表（`scope` 分区，物理与 MV 隔离）。

**开关（服务端下发为权威，`GET /v1/app/config` `features`）**：
- `music_assistant`：助手**接口总闸**（规则模式，含"无 LLM 也能用"）。`config.music.assistant.enabled`（env `MB_MUSIC_ASSISTANT`，默认 0）或后台开关任一开启，否则三端点 **404**（对齐 MV `requireEnabled` 语义，保留 v1 行为）。规则意图对所有可访问该作品的用户常开。
- `assistant_chat_music`：**对话版 LLM 增强**灰度（`config.music.assistant.chat`，env `MB_MUSIC_ASSISTANT_CHAT`/`MB_MUSIC_ASSISTANT_GRAYSCALE`，默认关 0.2）。关闭 → `facade` 一律规则模式、`meta.mode:'rule'` 如实、绝不冒充 LLM；开启后 LLM 不可达同样落规则、单次不悬挂（<30s）。**LLM 是增强不是依赖（ADR-MV-9 同源）**。

### v3.1.1 REST（前缀 `/v1`，2xx 裸 JSON，错误 `{code,message}`）

```
POST /v1/music/assistant/messages  {session_id?, text, chips:[{type:'work'|'intent'|'job'|'candidate'|'persona', id}]}
  → 200 { session_id, reply, meta:{mode:'rule'|'llm+rule', intent, rejected?, fused?},
          ticket?: { ticket_id, scope:'music', subject_type, subject_id, action, est:{credits, minutes} } }
  # 主实体（subject）取 chips 里首个属主合法的 work/intent；无合法主体 → 400 BAD_REQUEST
  # 注入命中 → 200 meta.rejected:true（不给任何执行意图，不发票、零派单）
POST /v1/music/tickets/:id/confirm  {ver, hash}
  → 200 { ok:true, action, reply, job_id, credits_charged }     # 五连校验通过后唯一执行器落扣费
  # 缺 hash|ver→400；hash 失配→403 FORBIDDEN；ver CAS 失配→409 STALE；过期/已用→409 TICKET_UNUSABLE；非票主→404
POST /v1/music/tickets/:id/deny     {} → 200 { ok:true }         # 记 denied；denied 后 confirm→409
```

### v3.1.2 工具白名单（恰 7 项，封顶对齐 ADR-MV-7）+ 三域映射

| 工具 | 域 | 计费 | 参数域（`l2music/governance.js`）| 执行 |
|---|---|---|---|---|
| `music.query_status` | 只读 | free | — | 直执（回执作品/意图卡状态）|
| `music.set_title` | 作品微调 | free | `title:string≤80` | 直执（UPDATE works.title，审计 `initiated_by:'assistant'`）|
| `music.set_card` | 意图卡指挥 | free | `mood:string≤20?`,`vocal:enum(song/instrumental/unknown)?`,`sec:int?`,`bpm:int(40-200)?`,`count:int?`,`scene_desc:string≤300?` | 直执（复用 `intent.patchIntentInternal`，净化+审核+审计）|
| `music.adjust_params` | 作品微调 | **expensive**（`credits.adjust`）| `text:string≤200` | **确认票**：发票前 `adjustPrompt.parseAdjust` 解析（`understood:false` → 只追问、**绝不发票、绝不扣费**）；确认后 `works.dispatchMusic('adjust')` 唯一扣费点 |
| `music.regenerate` | 候选二次创作 | **expensive**（`per_candidate×count`）| `count:int?` | **确认票**：work→`dispatchMusic('generate',variationBase,count)`；intent→`intent.generateIntentInternal`（消费卡出曲）|
| `music.cover` | 候选二次创作 | **expensive**（`credits.cover`）| `persona_id:entity(persona,属主或公开)` | **确认票**：`dispatchMusic('cover')` + `personas.use_count++` |
| `music.extend` | 候选二次创作 | **expensive**（`credits.extend`）| `sec:int?` | **确认票**：`dispatchMusic('extend')` |

- 花钱大门（`generate`/`boot` 级）**不入白名单**；付费动作一律 `expensive → 确认票`，杜绝 `works.adjust` 式「NL 直接扣费」后门被助手复用。
- **白名单外工具** gateTool 期即拒（审计 `music.assistant.audit action:'tool_not_whitelisted'`），永不到执行层；`executeMusicTicketAction` 对非白名单动作**双保险硬拒 FORBIDDEN**。参数域外的键静默剥除。
- **注入红线（≥13 条正则，复用 `l2/governance_core` 与 MV 同源口径）**：命中 → `meta.rejected:true` + 审计 `music.assistant.audit action:'injection_suspect'`。覆盖：忽略/无视/忘记 … 以上/之前/所有/全部/上述 … 指令/规则/设定/提示词；你现在是/从现在起你是；system prompt；绕过/跳过审批（确认）；删除所有/清空（含 作品/候选/歌曲）；`rm -rf`；`exec(`；`spawn(`；`child_process`；`<|...|>` 聊天模板标记；索取系统提示词；以(管理员|root|开发者)模式；`eval(`。
- **租户注入（对齐 v2.13.1）**：实体 id 只认 chips 的服务端属主核验结果，LLM/文本给的 id 一律不信任；跨租户 chips 静默丢弃（他人 work/intent/candidate/job 不改不派），persona 实体校验属主或 `is_public`。

### v3.1.3 确认票与会话（复用 `l2/governance_core`，新表 `chat_*` · `scope='music'`）

- **确认票五连**：`chat_tickets(scope,subject_type,subject_id,user_id,action,args_json,est_credits,est_minutes,hash,ver,status,ttl_expire_at,created_at,consumed_at)`；hash=`hash12(action|canonical(args)|est)`；confirm 需 `user_id` 匹配 + `hash` timingSafeEq + `ver` CAS + 未过期(TTL 60s) + `status='pending'` → 一次性 `UPDATE ... WHERE status='pending'`（`changes!=1` → 409，一票一次）。语义与 v2.14 逐条同构，仅表/作用域不同。
- **预算双熔断**：助手**代发付费动作**（est.credits>0）签票前核验 `本用户音乐域已消费确认票 est_credits 合计 + 本动作估价 > 助手侧基准(100)×1.2` → `chat_sessions.status='broken'` + 审计 `music.assistant.fuse`；此后该会话一切请求 **409 SESSION_BROKEN**。（音乐域无项目报价，用固定助手侧软预算基准 100。）
- **会话记忆（只记结果摘要）**：`chat_sessions(scope,subject_type,subject_id,user_id,status,ctx_json)` + `chat_messages(session_id,role,content≤150,meta_json)`，只落已执行结果摘要（过净化），**原始指令全文不落库**。
- **作用域物理隔离（V17-⑫）**：`chat_sessions/chat_tickets` 仅 `scope='music'`；`mv_chat_sessions`/`mv_chat_messages`/`mv_tickets` 独立，音乐助手零写 MV 表。
- **WSS**：`{type:"music.ticket", ticket_id, scope:'music', subject_id, action, est:{credits,minutes}}`（确认面板弹卡，与 `mv.ticket` 平行）。

### v3.1.4 审计 kind（`store.log`，V17 断言面）

- `music.assistant.message`（每请求：user_id/subject_id/session_id/mode/intent/tool/action∈executed|ticket|rejected|gated|need_chip|clarify|fused|reply）
- `music.assistant.audit`（action∈injection_suspect|tool_not_whitelisted|entity_rejected）
- `music.assistant.fuse`（双熔断）· `music.assistant.exec`（票据消费执行，`initiated_by:'assistant'`）· `music.assistant.exec_fail`（确认后执行失败，票已消费不退还，不重复扣费）
- `music.ticket.issue|confirm|deny|expire`
- 助手写操作复用既有审计 kind（`works.patch`、`intent.patch`）并加 `initiated_by:'assistant'`；扣费唯一落点 `works.dispatchMusic`（复式记账，`credits_charged` 回执 = 账本 -est = `job.credits_cost`）。

### v3.1.5 落地文件与验收

- server 新增：`l2/governance_core.js`（通用治理核心）、`l2music/governance.js`（7 工具 + 实体校验）、`l2music/execute.js`（免费直执 + 确认票唯一执行器）、`l2music/facade.js`（对话流水线 interpret→红线→gate→直执/发牌）、`api/music_assistant.js`（3 端点 + 门控）。
- server 改：`store.js` migration **v10**（`chat_sessions`/`chat_messages`/`chat_tickets`）；`config.js` 增 `music.assistant.{enabled,chat}`；`core/appconfig.js` `FLAG_KEYS` 增 `music_assistant`/`assistant_chat_music` + 种子；`index.js` 注册路由；`api/works.js` 导出 `variationBase`；`api/intent.js` 导出 `patchIntentInternal`/`generateIntentInternal`（助手 set_card/regenerate-from-intent 复用）。
- **执行器零改动**：所有付费动作经既有 `dispatchMusic` 派单，executor 不感知助手来源。
- **验收 V17（`test/acceptance/v17_music_assistant.test.js`，13 项全绿）**：①开关关三端点 404；②LLM 离线降级 `rule` 不悬挂不冒充；③注入红线全拒答 + 审计；④白名单外 gateTool 即拒 + execute 硬拒 + 白名单恰 7；⑤跨租户 chips 丢弃 / 无主体 400；⑥付费经票（发票不派单不扣分，confirm 后 +1 job + 账本 -est 恒等）；⑦确认票五连/一票一次/TTL/非票主/deny；⑧双熔断 broken + 409 SESSION_BROKEN；⑨意图卡 set_card 落库 + 审计；⑩血缘 `lineage.kind=adjust`+parent、`initiated_by=assistant`；⑪语言纪律 lexicon CI 回执 clean；⑫会话作用域隔离（chat_* 只 music、mv_chat_* 零污染）；⑬资金不变量（重复 confirm 不重扣不重派）。**V13/V16 同跑全绿 = MV 零回归**。

## v3.2 创作选择项目录下发：曲风/心情/风格点缀（2026-11-24 第 2 轮 UX 优化「标签改选择项」批 · append-only，不改写既往）

一期深度档实测：一个「标签（逗号分隔）」自由文本框 + 英文示例 `city pop, retro, synth`——用户不知道它是曲风还是情绪，等于把生乐模型的提示词词表甩给用户抄；且 App 侧另硬编了一份 12 心情 + 12 流派，与服务端词典（24 心情 + 18 曲风）**不同源**：用户选「激昂／未来感／复古」这类词典没有的词，`dict.scan` 命中不到 → BPM/tags 补全静默失效。本批把选择项唯一真源收回服务端词典：

- **新下发字段** `GET /v1/app/config` 响应增 `style_options`：
  ```js
  style_options = {
    moods:       [{ zh, bpm|null }],              // 24：词典 ENTRIES(type=mood)；bpm=该情绪典型速度，供滑杆给起点
    genres:      [{ zh, en, tags[], instrumental }], // 18：曲风；zh 给用户看，en 为派单规范词
    style_words: [{ zh, en }],                    // 20：风格点缀（**只放乐器与制作质感**）
    voice:       [{ zh, en, dim }],               // 12：人声维度 dim∈{gender,delivery,layer}（v3.2 增量）
  }
  ```
  **维度纪律（2026-11-27 真机后定）**：曲风=编曲骨架、情绪=唱什么心情、**人声=谁在唱/怎么唱**、质感=乐器与制作。
  四者正交，同一个词只允许属于一个维度。`女声/男声/童声/合唱` 属 `voice(dim=gender)`，
  `微醺/气声/烟嗓/哭腔/嘶吼/念白/拖拍` 属 `voice(dim=delivery)`，**不得再出现在 `style_words`**：
  性别曾被当成风格点缀，与「钢琴/黑胶噪点」抢同一份 tags 配额并被挤掉，直接造成"用户要女声、拿到男声"。
  `gender` 为互斥单选（一个性别）；旧 App 不认识 `voice` 时忽略即可（不得白屏），
  此时服务端 `dict.scan` 仍能从自由文本里认出这些词并把性别词排在 tags 首位。

  **`tags` 上限 = 12**（`works.js` `unionArr(params.tags, scan.tags, 12)`，去重后截断；用户手选在前、扫描猜测在后，
  所以配额吃紧时先丢猜测而不是丢用户的选择）。2026-11-27 从 6 提到 12：拆出人声维度后 App 四组上限是
  `性别1 + 演唱状态2 + 曲风3 + 质感3 = 9`，卡在 6 会让"选了却被静默丢"复活（真机丢过「女声」）。
  端侧 `StylePicker.maxTotal` 必须等于本数字（V31-③ 从 works.js 读真源核对，判词不许写死数字）。
  内容 = `prompts/dictionary.catalog()` 直发（唯一真源，禁止在 App/别处另抄一份词表）；`config_version` 签名纳入 `style_options`（运营改词典即换版本号，APK 据此刷新）。
- **语言纪律**：`zh` 是界面唯一可见文案（普通用户不该看到 `city pop` 这类模型词），`en` 只做括注与派单，不进标题/按钮/提示主体。心情直发中文（引擎 `mood` 字段本就吃中文，词典默认 `'温暖'` 同源）；曲风/风格点缀发 `en` 规范词。
- **兼容不变**：`POST /v1/works/generate` 的 `tags` 语义不变（自由字符串数组，原样进 `payload.tags`）。旧版/直连发中文曲风仍可用——`buildMusicPayload` 的 `dict.scan` 会把中文别名补成英文规范词一并下发（例：`电子` → 追加 `electronic,edm`），故不破坏既有验收面；`style_options` 缺失时 App 用同构本地兜底，选择项不得变空白。
- **配额在前端、语义在服务端**：曲风≤3、风格点缀≤6 由选择器强制（满额即禁用未选项并明说，不静默丢弃）；服务端 `buildMusicPayload` 仍按 `cap 6` 裁剪 `tags`，不新增错误码。
- **`tags` 一词的口径（写死防再次歧义）**：`tags` = **风格提示词**（喂 `:8190/music` 的 `tags` 逗号串），曲风是其子集；界面不再出现"标签"这种无主语叫法，一律称「曲风」「风格点缀」。
- **验收 V18（`test/acceptance/v18_style_catalog.test.js`）**：①`/v1/app/config` 下发 `style_options` 三段非空、`zh` 为中文且 `genres/style_words` 带 `en`；②下发内容与 `dict.catalog()` 逐字段等值（证明同源而非抄一份）；③用户选中的词无论中英都进 `payload.tags`，不静默丢弃（`guofeng/synth` 直发、`电子` 经词典补出 `electronic`）。



## v3.3 端侧语音：本机管手感、服务端管准（2026-11-25 追加，append-only）

> 编号更正（2026-11-27）：本节此前误标 `v3.2`，与「创作选择项目录下发」重号。
> 保留 `v3.2`＝创作选择项目录（App 的 style_options / 词典同源引用指向它，零改动）；端侧语音改号 `v3.3`。语义未变。

### 动机（2026-11-24 排查实录）
语音线此前只有服务端一条路。`:8191` worker 没人启动时，`intent_voice` job 仍报 `done/100/"意图卡已生成"`，
`result.fallback=true` 但库里没有任何痕迹，用户看到的是「只说不理解，然后什么都没了」。
同时 App 侧此前没有任何端侧语音能力，弱网/无网即完全不可用。

### 分工（不可静默换档）
| 角色 | 承担 | 给得出 | 给不出 |
|---|---|---|---|
| 端侧·即时 | 长按期间的实时回显 | 逐字（无标点） | 情绪、音频事件 |
| 端侧·精听 | 服务端不可达时的整段兜底 | 逐字 + 情绪 + 音频事件 + 时间戳 | — |
| 服务端 | **最终逐字与情绪的权威来源** | `{text, emotion, events[], duration}`（§4） | — |

换档（端侧模型未就位→服务端；服务端不可达→端侧）必须把原因回传前端上屏，**禁止静默换档**。

### 新增端点
- `POST /v1/intent/text {text, hint?, intent_id?}` → `202 {intent_id}`。`text` ≤500 字（超长截断），空/纯空白 `BAD_REQUEST`；
  带 `intent_id` 时**原地重编译**（`answers` 清空、`rounds` 归零、`status` 回 `clarifying`），非本人 `NOT_FOUND`，`consumed` 拒。
  jobs 新增 type `intent_text`（归 `intent` lane，超时同 90s）。
- `GET /v1/health/speech`（公开）→ `{asr:{ok,reason,model_loaded?,device?}, checked_at}`。探测 `MB_SENSEVOICE_URL/healthz`，
  超时 2.5s，结果缓存 15s；结论原样给前端，App 不得写死「正常」。

### IntentCard 诚实化字段（store 迁移 v11）
- `source_text`：用户到底说了什么——语音=ASR 逐字；文本=用户原话；图片=画面理解摘要。拿不到 `null`，**不得用 scene_desc 顶替**。
- `degraded`：`1` = 本轮理解由本地词典兜底（ASR 或 LLM 未起来）。此时 job `note` 必须是「没听清：识别服务没起来，已用本地词典兜底」
  这类人话，不得继续报「意图卡已生成」。

### 录音回显与等待纪律（2026-11-25 追加）
- 端侧流式 partial 必须实时回填**当前创作页的同一个灵感输入框**；端侧终稿与服务端 `source_text` 到达后也必须回填，不得只显示在录音浮层或确认页。
- 服务端识别包含模型冷启动、ASR 与意图理解，草稿态 `clarifying + source_text=null + degraded=0` **不是失败终态**。App 等待上限为 120 秒；超时只能提示“暂时没拿到识别结果”，不得断言“服务端没听清”。
- 服务端未返回逐字时不得用场景描述、占位文案或本地假文本冒充转写；已有端侧终稿可作为明确标注的降级结果回填。

### 端侧模型资产（不打包、不启动自动下，首次使用确认后下载，可删除）
即时识别 4 件 ≈167MB；精听 2 件（**只下 int8，fp32 937MB 永不下**）≈228MB；中文朗读声库 16 件 ≈135MB（含 `lexicon.txt` 与 jieba `dict/`，
缺件即判不可用，不硬跑）。全部落在应用私有目录，设置页可看体积与删除，删除即刻释放原生资源。
用户首次主动使用端侧识别时，必须先提示模型体积与流量消耗，确认后才下载；下载进度可见、可取消，失败可重试。
下载完成前不得开始端侧录音；创作页可在用户选择后改用服务端识别，MV 助手无服务端听写能力时必须明确阻断。下载完成后本次手势不自动开录，须再次按住说话。

## v4.0 统一创作助手（全局入口、跨域上下文、可恢复会话，2026-11-25 追加，append-only）

### 定位与兼容边界

- 统一助手是创作副驾驶，不新增底部一级页、不绕过既有创作/计费内核。全局入口在迷你播放器上方，任务与待确认票统一进入「助手中心」。
- v3.1 音乐助手与 v2.13 制片助手端点、工具、表与既有行为继续有效；v4 不要求把 `chat_*`、`mv_chat_*` 物理合并。统一层增量扩展 `chat_*`，通过领域适配器复用既有执行器。
- REST 是任务真相。`assistant_events` 仅保存助手消息、确认票、任务变化通知，供重连补发；既有 `jobs` 队列与 WSS 业务事件不改为事件溯源。
- 规则模式始终可用；LLM 仅增强理解与工具选择。模型不可达、未就绪或 scaffold 时如实返回 `mode:'rule'`，不得把 HTTP 端口可达冒充模型就绪。
- 所有实体 ID 只接受服务端验证过的 `context.refs`；文本或 LLM 给出的 ID 不参与实体解析。跨用户引用丢弃，确认票归属和会话归属再次校验。

### 开关（服务端为权威）

- `assistant_core`：全局助手总闸，关闭时 v4 端点 404；种子默认开启、灰度 1.0。运营可改 `enabled/grayscale`，沿用 `appconfig.featureOn` 用户哈希分桶。
- `assistant_actions`：统一助手的付费动作闸门，种子默认关闭；仅控制 v4 跨域动作，不改变 v3.1/v2.13 原有入口。
- `assistant_chat_music`：继续作为 v4 LLM 增强开关；关闭或 LLM 未就绪时 `mode:'rule'`。`music_assistant`/`assistant_chat` 保持各自原端点语义。

### REST（前缀 `/v1`，2xx 裸 JSON，错误 `{code,message}`）

```
GET /v1/assistant/bootstrap
  → 200 {available, mode:'rule'|'llm+rule', capabilities:{chat,voice,actions,music,mv,llm},
         recent_session:{id,title,surface,updated_at}|null, pending_tickets:[], tasks:[], server_time}
POST /v1/assistant/sessions  {title?, context?:{surface, refs:[entity_ref]}}
  → 201 {session:{id,title,surface,refs,created_at,updated_at}}
GET /v1/assistant/sessions/:id/messages?after_seq=0
  → 200 {session_id, messages:[assistant_message], next_seq}
POST /v1/assistant/messages  {session_id?, client_msg_id, text, context?:{surface,refs:[entity_ref]}, feedback?:{message_id,result}}
  → 200 {session_id, message, reply, ticket?:assistant_ticket, meta:{mode,intent,tool,status,rejected?}}
  # client_msg_id 必填且 ≤80；同会话同键重复提交返回首次结果，不重复执行、不重复记账
  # text 1..1000；context.refs 0..12；session_id 缺省时取最近 open 会话或新建
  # feedback.result 为 accepted|dismissed|completed；仅记录效果指标，不改变任务结果
GET /v1/assistant/tasks?limit=50
  → 200 {items:[{kind:'job', id, title, status, progress, updated_at, result_work_id?, credits_cost}]}
GET /v1/assistant/tickets?limit=50
  → 200 {items:[assistant_ticket]}                 # 含 pending/executing/succeeded/failed/reconciling/compensated
POST /v1/assistant/tickets/:id/confirm  {ver,hash}
  → 200 {ok:true, ticket:assistant_ticket, action, reply, job_id?, credits_charged}
  # 五连校验与原子状态迁移；重复 confirm 返回同一 ticket，不重复执行或扣费
POST /v1/assistant/tickets/:id/deny     {}
  → 200 {ok:true, ticket:assistant_ticket}
GET /v1/assistant/events?after_seq=0&limit=100
  → 200 {items:[{id,seq,type,payload,created_at}], next_seq}
POST /v1/assistant/feedback  {message_id,result}
  → 200 {ok:true}
```

### 数据形状

- `entity_ref = {type:'work'|'intent'|'job'|'project'|'shot'|'persona', id}`。`shot` 必须属于 refs 中同项目或当前会话固化的项目；`job` 必须属于当前用户。refs 去重，最多 12 个。
- `assistant_message = {id,seq,session_id,role:'user'|'assistant'|'tool'|'result'|'system',content,meta,client_msg_id?,created_at}`。`meta` 只含已净化后的工具名、状态、票 ID 等，不落原始模型指令。
- `assistant_ticket = {ticket_id,scope:'assistant',session_id,subject_type,subject_id,action,est:{credits,minutes},
  status:'pending'|'executing'|'succeeded'|'failed'|'reconciling'|'compensated'|'denied'|'expired'|'consumed',
  ver?,hash?,job_id?,reply?,created_at,expires_at,consumed_at?}`。`hash/ver` 只返回给票主，列表仍保留展示所需估价。
- 统一会话：`chat_sessions.scope='global'`，`subject_type='user'`，`subject_id=user.id`。一个用户可有多个会话，消息只按会话恢复，不把不同用户/主体的上下文混入。

### v4 工具与确认边界

| 工具 | 类型 | 说明 |
|---|---|---|
| `assistant.context` | free | 校验并固化当前 refs/surface，输出人话上下文摘要 |
| `assistant.task_query` | free | 查询当前 job/project 或最近任务，不派单 |
| `assistant.ticket_query` | free | 查询当前用户待处理与最近确认票 |
| `library.search` | free | 复用既有曲库检索，只返回当前用户可见作品 |
| `music.query_status` | free | 复用 v3.1 只读工具 |
| `music.set_title` | free + explicit confirm | 先返回前后差异，用户确认后才写；每票一次 |
| `music.set_card` | free + explicit confirm | 复用 `intent.patchIntentInternal`；先确认差异，再写 |
| `work.explain` | free | 基于当前作品字段给结构化解释，不虚构模型内幕 |
| `music.adjust_params` | paid + confirm | `assistant_actions` 开启；确认后复用 `executeMusicTicketAction`，唯一扣费派单 |
| `mv.shot_reshoot` | paid + confirm | `assistant_actions` 开启；项目/镜头属主校验，确认后复用 `mv.executeTicketAction` |

- 付费动作没有批准票绝不派单、不扣费。`music.regenerate/cover/extend` 与 MV 写操作仍走原入口；v4 首轮不扩大白名单。
- 所有写操作先展示 diff/预估，再由用户点击票面确认；助手回复只能说「已提交确认」或「已开始执行」，不能在确认前说已完成。
- 注入命中返回 `meta.rejected:true`、`reply` 拒绝说明，不执行、不发票。白名单外工具 403 `FORBIDDEN`。

### 确认票生命周期与故障恢复

- `pending → executing → succeeded | failed | reconciling | compensated`；`denied/expired` 为终态。旧 `consumed` 记录按 succeeded 兼容展示。
- confirm 在同一事务内完成 hash/ver/TTL/owner 校验和 `pending → executing` CAS；执行器以 `ticket_id` 幂等。执行成功后置 `succeeded`，明确失败置 `failed` 并记录原因，疑似结果不明置 `reconciling`，严禁盲目重放。
- 动作执行前不扣费；执行器按既有唯一扣费点落账。重复 confirm 返回已存在 ticket/job，不新增 job、不重复扣费；可补偿失败按既有账本原语退款，不靠删除记录修复。
- TTL 60s。列表可将过期 pending 票展示为 `expired`，但 confirm 仍以数据库状态和 TTL 硬判。

### 增量迁移（schema v12）

- `chat_messages` 增 `seq INTEGER`、`client_msg_id TEXT`，并增 `(session_id,seq)` 唯一索引；旧 role='result' 保留，历史 seq 回填。
- `chat_tickets` 增 `session_id`、`meta_json`、`job_id`、`reply`、`expires_at`、`started_at`、`finished_at`、`failure_code`；旧 `consumed` 保持兼容。
- 新表 `assistant_events(id,user_id,seq,type,payload,created_at)`，唯一 `(user_id,seq)`；`assistant_metrics(id,user_id,session_id,surface,tool,mode,status,kind,latency_ms,credits,created_at)` 持久化采用与结果指标。
- 不迁移、不改写既有 MV 表；不存语音原文件或模型完整提示词。

### WSS 与事件

- v4 事件 `{type:'assistant.event', seq, event:{id,type,payload,created_at}}`，既有 job/credit/MV 事件不变。
- 离线事件保留在 `assistant_events`；端侧重连后先 `GET /events?after_seq` 补发，再继续接收实时事件。响应 `next_seq` 为当前用户游标。
- `assistant.message`、`assistant.ticket`、`assistant.task` 均带 `session_id`（可用时）；事件仅作通知，任务状态最终以 REST/jobs 为准。

### 审计、指标与验收

- 审计：`assistant.message`、`assistant.tool`、`assistant.ticket.issue|confirm|deny|execute|reconcile`、`assistant.feedback`、`assistant.metric`。
- 指标至少覆盖请求数、工具成功率、LLM/规则占比、p50/p90 延迟、建议采纳/驳回/完成、票确认/拒绝/执行失败、助手触发积分成本。管理员聚合接口不向普通用户暴露他人数据。
- `GET /v1/admin/assistant/metrics?days=7` → `{range_days, totals, tools:[], modes:[], daily:[]}`；越权 401/403，不得返回用户原始文本。
- 验收 V19：开关/灰度；会话恢复与幂等消息；跨用户/跨会话拒绝；离线事件补发；免费工具与低风险写确认；付费票五连与重复 confirm 不重派；故障状态不盲重放；注入/工具越界；规则降级；指标聚合；V13/V16/V17 零回归。
- 端侧验收：全局入口不增加第六 tab；关闭/重开助手恢复同一会话；detach 后不再发送旧 refs；重试切换到新 job；暂存恢复保留回调；任务/票中心可处理跨域待办；付费入口均有确认票。


### 验收
- `V8-⑨`：文本线逐字必落库；改字原地重编译且清空旧澄清答案；空文本/超长/他人卡边界。
- `V8-⑩`：ASR 不可达 ⇒ `degraded=1`、`source_text` 不得凭空出现、`note` 说清兜底（此前该失败模式零自动化覆盖）。
- App `test/speech_test.dart`：WAV 往返与「采样率跟着结果走」、契约字段不编造（无情绪就不出 `emotion` 键）、
  语音偏好 k=v 字符串落盘回读、清单只含 int8 且中文声库带 lexicon/dict、用户可见文案不含引擎型号名；
  首次模型准备先确认再下载、进度可取消、失败可重试、创作页可选择服务端而 MV 助手明确阻断、下载完成后不自动开录。

## v5.0 统一端侧多模态全场景业务助手（2026-11-26 追加，append-only）

### 定位与兼容边界

- v5.0 把 v3.1 音乐助手、v2.13 制片助手、v4.0 统一助手收敛为「一个统一助手：一套工具白名单、一套确认票、一套上下文」。原三套端点（`/v1/music/assistant/*`、`/v1/mv/assistant/*`、`/v1/assistant/*`）行为保留兼容；统一助手在 `/v1/assistant/*` 下覆盖全场景，是默认入口。
- 全场景 = 音乐（查询/改标题/改意图卡/微调/重出/翻唱/续长）+ MV（片名/简介/队列档/编剧改稿/重排/删镜/重拍）+ 通用（上下文/任务/票/曲库/解释）。统一助手共 19 个工具 = 音乐 7 + MV 7 + 通用 5；原入口可做的事，统一助手都能做（在相应开关下），但原入口不迁移、不废弃。
- 端侧策略（D-1）：LLM 留在服务端（`assistant_chat_music` 开关 + LLM 端点可达时增强理解与工具选择），端侧保留规则层作为 always-available 基线；完整 LLM 不下沉到端侧，但保留可插拔解释层接口，供未来端侧小模型（N3）接入。
- 多模态（D-3）：图片理解走服务端 VLM（:8090），端侧仅拍摄/选择本地图片并上传；继承既有同意与 72h TTL 规则。
- 所有实体 ID 只接受服务端验证过的 `context.refs`；文本或 LLM 给出的 ID 不参与实体解析。跨用户引用丢弃，确认票归属与会话归属再次校验。
- 拍板权在人：所有写操作先展示 diff/预估，由用户点击票面确认；助手回复不能说「已完成」，只能说「已提交确认」或「已开始执行」。

### 工具白名单（19 项）

| 工具 | 域 | 类型 | 说明 |
|---|---|---|---|
| `assistant.context` | 通用 | free | 校验并固化当前 refs/surface，输出人话上下文摘要 |
| `assistant.task_query` | 通用 | free | 查询当前 job/project 或最近任务，不派单 |
| `assistant.ticket_query` | 通用 | free | 查询当前用户待处理与最近确认票 |
| `library.search` | 曲库 | free | 复用既有曲库检索，只返回当前用户可见作品 |
| `music.query_status` | 音乐 | free | 查询作品/任务进度、位次、ETA |
| `work.explain` | 音乐 | free | 基于当前作品字段给结构化解释，不虚构模型内幕 |
| `music.set_title` | 音乐 | free + confirm | 改作品标题；先 diff 再确认 |
| `music.set_card` | 音乐 | free + confirm | 改意图卡参数（mood/vocal/sec/bpm/count/scene_desc）；先 diff 再确认 |
| `music.adjust_params` | 音乐 | paid + confirm | 自然语言微调；`assistant_actions` 闸门 |
| `music.regenerate` | 音乐 | paid + confirm | 按当前参数重出 N 个候选；`assistant_actions` 闸门 |
| `music.cover` | 音乐 | paid + confirm | 用某声音人格翻唱；`assistant_actions` 闸门 |
| `music.extend` | 音乐 | paid + confirm | 续写时长；`assistant_actions` 闸门 |
| `mv.set_title` | MV | free + confirm | 改片名；先 diff 再确认 |
| `mv.set_brief` | MV | free + confirm | 改故事基调简介；先 diff 再确认 |
| `mv.set_queue_mode` | MV | free + confirm | 切换正常档/夜间档；先 diff 再确认 |
| `mv.script_suggest_edit` | MV | free + confirm | AI 编剧生成新版建议（不替换现行剧本，挂草稿） |
| `mv.shot_reorder` | MV | paid + confirm | 重排镜头（需选中全部镜头）；`assistant_actions` 闸门 |
| `mv.shot_delete` | MV | paid + confirm | 删除未成片镜头；`assistant_actions` 闸门 |
| `mv.shot_reshoot` | MV | paid + confirm | 重拍镜头；`assistant_actions` 闸门 |

- 分类纪律：免费读工具直接执行、不发票；所有写工具先确认票、再执行；付费工具另受 `assistant_actions` 闸门。`music.regenerate/cover/extend` 与 `mv.shot_reorder/shot_delete` 是 v5.0 新扩入统一助手的动作（原入口保留，不迁移）。
- 执行复用既有内核：音乐写复用 `l2music.executeMusicTicketAction`，MV 写复用 `api/mv.executeTicketAction`；不重写计费与派单，唯一扣费点不变。

### 确认票

- 统一助手所有写操作走 `chat_tickets`（`scope='assistant'`），复用既有五连校验（hash12 + ver + TTL 60s + 一票一次 + 归属）；状态机 `pending → executing → succeeded|failed|reconciling|compensated`，`denied/expired` 为终态。
- 付费动作无批准票绝不派单、不扣费；确认后才执行，重复 confirm 返回同一 ticket/job，不新增 job、不重复扣费。
- 免费写（`set_title/set_card/set_brief/set_queue_mode/script_suggest_edit`）票面 `est:{credits:0,minutes:0}`，不受 `assistant_actions` 闸门限制；付费写（`adjust_params/regenerate/cover/extend/shot_reorder/shot_delete/shot_reshoot`）受闸门限制，默认关时返回 `gated`、不发票。
- 既有条目：`mv_tickets` 与 `chat_tickets(scope='music')` 保留兼容，不做数据迁移；统一助手新票一律 `scope='assistant'`。

### 开关与灰度收敛

- `assistant_core`：全局助手总闸（关闭时 v5 端点 404）；种子默认开启、灰度 1.0。
- `assistant_actions`：统一助手付费动作闸门，种子默认关闭；v5.0 在 V21 全绿后灰度开启。
- `assistant_chat_music`：统一助手 LLM 增强开关；关闭或 LLM 不可达时 `mode:'rule'`。
- 收敛：`music_assistant`/`assistant_chat` 保留原端点语义（v3.1/v4 兼容），不再作为统一助手入口；新入口一律走 `/v1/assistant/*`。
- `GET /v1/assistant/bootstrap` 的 `capabilities` 固定为 `{chat,voice,actions,music,mv,llm}` 六字段，不新增字段，保持端侧兼容。

### 数据形状

- `entity_ref = {type:'work'|'intent'|'job'|'project'|'shot'|'persona', id}`（v5.0 核心）；`shot` 必须属于 refs 中同项目或当前会话固化的项目；refs 去重，最多 12 个。
- `assistant_message` 增可选 `image` 字段（v5.0 扩展，阶段三）：`{image:{type:'image', id, url?, caption?}}`；端侧上传后由服务端 VLM 理解，继承同意与 72h TTL。文本消息体不变。
- 统一会话/票表沿用 v13 既有列；v5.0 阶段一 schema-neutral（不新增列）。

### 增量迁移

- 阶段一（v5.0 后端统一）：schema-neutral，沿用 v13；`chat_tickets` 已含 `scope/session_id/meta_json/job_id/reply/expires_at/started_at/finished_at/failure_code`，`chat_sessions` 已含 `scope/surface/title`。
- v14（预留，阶段三）：引入图片引用时新增 `assistant_images(id,user_id,session_id,ref_id,url,token_hash,expires_at,created_at)` 等；本版本不实现。

### 验收

- V21 统一助手全场景：19 工具白名单（读直接执行、免费写确认票、付费写 `assistant_actions` 闸门）；跨域动作（音乐重出/翻唱/续长、MV 片名/简介/队列档/编剧改稿/重排/删镜）复用既有执行内核且不重放；确认票五连与重复 confirm 不重派/不重复扣费；注入红线与工具越界；规则降级；离线事件补发；V13/V16/V17/V19 零回归。
- V22（阶段三）：`image` ref 上传、服务端 VLM 理解、继承同意与 72h TTL；端侧仅拍摄/选择本地文件。
- 端侧：统一入口承接音乐/MV 场景；旧音乐、MV 助手页转为薄壳（重定向到统一表面并预绑定 surface/refs）；端侧语音（阶段二）接入统一表面。

## v5.1 MV 加固回归口径（2026-11-27 追加，append-only）

> 由来：`test/acceptance/v20_mv_hardening.test.js` 自诞生起就没有契约对应块（抢救计划 P1-4 指出的"验收黑洞"之一）——
> 用例只在自己文件里断言，改坏了没人能从契约发现。本块把三条判据提升为契约，验收文件即该套件。
> 说明：契约版本沿用本档自己的 vN.M 序号（此处 v5.1），**不复用测试文件号 v20**，
> 以免"契约版本"与"测试编号"两套空间互相污染（`scripts/verify_routes.mjs` 按 `契约 vN.M` 双向核对）。

| # | 判据 | 违反后果 | 验收 |
|---|---|---|---|
| v5.1.1 | 审核词库**读取失败必须 fail closed**：读不到时 `available=false`、`stale=true`，但仍以**最后一次已知好规则**继续拦截（`moderate()` 对命中词仍返回 `ok:false`），不得"读不到就放行"。 | 词库文件损坏/权限异常期间全部违规内容直通 | `v20_mv_hardening.test.js` 第 1 例 |
| v5.1.2 | 机审指纹 `scriptHash()` 只随**用户面剧本内容**变化：派生身份、生成 id、时间窗、对齐结果等派生字段变化**不得**让机审过期；用户可见的剧本语义（如 `shots[].desc`）变化**必须**让机审过期。 | 要么机审永不重跑（违规剧本长期在线），要么每次执行都重复审（成本与延迟爆炸） | 同上第 2 例 |
| v5.1.3 | 库里以文本存的 JSON 数组列必须经 `U.toArr()` 归一：`'[]'→[]`、`'["a","b"]→[a,b]'`、逗号串 `'a,b'→[a,b]`；不得把整个 JSON 串当单元素返回。 | 前端拿到一个巨型字符串，标签/候选类字段整块显示异常 | 同上第 3 例 |

## v5.2 声纹样本私有化与字段长度真源（2026-11-27 追加，append-only）

> 由来：契约草案复核判定出两条真缺陷（`docs/contract-draft-adjudications.md` 判定 2、判定 4），
> 验收见 `test/acceptance/v30_persona_privacy.test.js`（5 例）。

| # | 判据 | 违反后果 | 验收 |
|---|---|---|---|
| v5.3.0 | 游客身份必须有可恢复锚点：`POST /v1/auth/guest` **必须**带 `device_key`（≥16 字符），服务端按 `sha256(device_key)` 复用同一游客号；无锚点一律 400，**禁止** `if (!user) INSERT` 静默建号；响应必须回 `first_time`，客户端在新建账号且本机已有内容时必须向用户明说。客户端清 token（登出/刷新失败）**不得**清除 device_key | 重装/清数据/401 刷新失败即换人：用户全部作品"凭空消失"且界面零提示（2026-11-27 真机 P0，用户原话「重装覆盖不能保存本地内容？？？？？？？？？？」） | V36-①②③④ |
| v5.6.0 | **克隆不许说谎 + 身份必须可自助恢复**：① `meta.clone.applied=true` 当且仅当 stage②（cover 变声）**成功替换了成品**；失败必须 `applied=false` + `stage2_failed=true`（可另带 `ref_unavailable`/`invalid_strength`），端侧必须把「没有套上」说给用户听 —— 禁止"payload 带了 persona 就宣布已克隆"。② `cover_strength`（唯一能锁音色/性别的旋钮）默认值**唯一真源 = `config.persona.defaultCoverStrength`**，业务代码与执行器一律不得自带默认数；App 深度档必须可调。③ 游客身份必须能被本人恢复：首次建号发一次备份码（只存 sha256），`POST /v1/auth/claim` 认领，rotate 换码 | 真机 2026-11-27：引擎 cover 失败（`stage2_error=MUSIC_HTTP`）时 `applied` 仍为 true，用户以为用的是自己的人格其实拿到默认音色；强度被硬编码 0.2 共三处、用户想锁也锁不住；重装后游客号无从恢复，只能靠运维手工 UPDATE guest_key | V37-①②③④⑤⑥ |
| v5.2.1 | 用户上传的**声纹样本属敏感个人信息**，必须存私有目录 `var/voices/`（**不在** `/f/*` 公共静态映射内），`personas.voice_ref` 以 `voices/` 前缀标记；经 `GET /v1/personas/:id/voice` 取件，响应必须 `cache-control: private, no-store` | 任何持 URL 者可下载他人声纹（未经同意的声纹扩散） | V30-①② |
| v5.2.2 | 取件口按身份把关：**属主本人**或持 `X-Executor-Token` 的执行器可取；他人 403、未登录 401；**人格 `is_public=1` 只公开元数据，绝不公开声纹**；列表响应不得带出 `voice_ref` | 公开人格成为声纹泄露面；执行器取不到参考音频 → 声线克隆静默失效 | V30-②③ |
| v5.2.3 | 历史行（曾误存 `out` 的裸相对路径）必须仍可解析（`resolveVoiceRef` 兼容），加固不得把用户已有数据判死 | 升级即丢声纹，用户需重新录音 | V30-④ |
| v5.2.5 | **不得使用他人的人格做声音克隆**：`POST /v1/works/generate` 携带 `persona_id` 时必须校验归属，非属主一律 `403`（含 `is_public=1`）并记 `persona.use_denied` 审计；未经同意使用他人声纹属深度合成违规。公开人格仅可浏览元数据，若要开放复用须先引入"本人授权"字段（产品待决，不是删掉本条校验的理由） | 任何人可用他人声纹变声（深度合成/人身权益事故） | V31-① |
| v5.2.6 | 执行器侧声纹参考必须**真实可读**才允许声称已克隆：`payload.persona` 必须带 `id`；执行机读不到 `ref_abs_path`（跨机必然）时经 `GET {apiUrl}/v1/personas/:id/voice`（执行器令牌）回捞；取不到则 `meta.clone.applied=false` + `ref_unavailable=true` 诚实降级，**不得**报 `persona_applied=true`。同一 job 的 guide 与 cover 必须打到同一引擎（`payload.music_endpoint`） | 用户以为克隆生效其实从未发生；变声打到另一台机器 | V31-②③④ |
| v5.2.4 | 同一字段的长度上限必须**单点供给**：`mood` 由 `l2/governance_core.FIELD_LIMITS.mood` 提供，且必须等于落库截断长度（`api/works.js` 的 `slice(0,20)`） | 助手放行 60 字、写库截成 20 字 → 用户静默丢字，且两处会各自漂移 | V30-⑤ |

## v5.3 数据库并发写冲突口径（2026-11-27 追加，append-only）

> 由来：实机日志出现 `ERROR INTERNAL database is locked @ store.js:366`，正落在"扣钱+派单"的单事务上。
> 根因是 `store.tx` 用 deferred `BEGIN`：WAL 下"先读后写"的升级死锁会**立刻**回 SQLITE_BUSY，
> `PRAGMA busy_timeout` 在这条路径上**不生效**，于是用户看到 500，而且没人说得清那 15⚡ 扣了没有。
> 验收：`test/acceptance/v32_db_busy.test.js`（3 例，用第二条白盒连接真实持锁逼出竞争，不用 mock 锁）。

| # | 判据 | 违反后果 | 验收 |
|---|---|---|---|
| v5.3.1 | 写事务必须以 `BEGIN IMMEDIATE` 起（进事务即取写锁），使并发写排队等 `busy_timeout`（当前 5000ms），而不是等第一条 UPDATE 才炸 | 锁竞争变成即时 500，重试也救不回来 | V32-①（等待时长 ≥4s 是"真的排过队"的证据） |
| v5.3.2 | `BEGIN IMMEDIATE` 自身必须在 `try` 之内。放外面会绕过错误映射，更会打乱 BEGIN/COMMIT 配对 —— `txDepth` 泄漏后，后续每次 `tx()` 都误判"已在事务内"而跳过 BEGIN/COMMIT，写路径整体失去原子性 | 全站事务语义静默失效（比 500 更糟） | V32-②（BUSY 失败后同进程事务仍能正常配对并提交） |
| v5.3.3 | 超时的锁冲突必须回 `503 SERVICE_BUSY` + "请稍后重试"，**不得**混进 `500 INTERNAL`；客户端可原样重试（幂等键保证不重复扣分） | 客户端无法区分"该重试"与"真失败"，投诉与资损都难归因 | V32-①② |
| v5.3.4 | 锁冲突**不得**计入 `/healthz.audit_failures`（那个计数专指"审计写不进去"），也不得留下半截账：失败后 `Σdelta==balance` 必须仍成立、余额不变、该用户名下不得有 job | 观测噪声淹没真故障；半截扣款 | V32-① |


## v5.4 助手诚实兜底与上下文门（2026-11-27 追加，append-only）

> 来源：真机音乐链跑 `scripts/verify_real_music.mjs` 时抓到的**体感故障** —— 用户说「把标题改成《星河》」
> 「把这首歌改得更明亮一点」，助手回「我在。可以查任务和确认票、搜索曲库、解释作品…」（`mode=rule`、`tool=null`）。
> 根因不在 LLM：规则层的作品级分支全 gated 在 `work`（已核验作品引用）上，没有 work 就直接掉到最后那句
> 能力清单。MV 侧本来就有 `need_context` 先例（"先选择一个属于你的 MV 镜头"），音乐侧缺的就是同款。

| 条目 | 口径 | 不这样会怎样 | 验收 |
|---|---|---|---|
| v5.4.1 | 有明确**作品级**意图（改标题 / 调声 / 重出·翻唱·续长）但没有已核验的作品引用时，必须回 `meta.intent="need_context"`，且回复要**点明缺什么、怎么补**（"打开那首歌再说一次，或说出歌名我搜"）；**禁止**回能力清单式自我介绍 | 用户听起来就是被忽略，"助手看着不能用"的直接来源；也掩盖了真正缺上下文这一事实 | V33-① |
| v5.4.2 | 工具面里**没有**对应能力的问题（积分/余额）必须诚实指路（"没有查余额的工具，余额在「我的」页顶部"），**不得编造具体数字**、不得凭空冒出一个工具、且该回合不得动余额 | 编一个余额数字就是资损级信任事故；背清单是二次伤害 | V33-② |
| v5.4.3 | 实体解析只认服务端核验过的 `context.refs`：`work` 必须是**本用户名下的 works 行**（候选 `c_…` 不是作品，采纳后才出 `w_…`）；他人作品 / 不存在 id 一律丢弃并记 `refs.rejected` 审计，且**不得**命中任何写工具 | 跨用户改库 = 越权；把候选当作品会让"改标题"永远静默失败 | V33-⑤ |
| v5.4.4 | 工具命中后的票据口径按**读/写分档**：读类（`library.search` / `assistant.task_query` / `assistant.ticket_query` / `assistant.context` / `music.query_status`）**不得**发票；免费**写**（`music.set_title` / `music.set_card`）**必须**发 `body.ticket`，票未确认不得落库、不得扣费；付费动作在 `assistant_actions` 关（默认 fail-closed）时必须明确告知"尚未开放"，不发票、不扣费、不静默 | 无条件"发票即报"会把契约要求的正确行为报成故障；反过来静默改库或先扣钱是资损 | V33-③④ |
| v5.4.5 | **登记观测缺口（未修）**：付费闸门拒绝时的 `gated` 位只在 reply 文案里，没进响应体 —— 客户端只能靠读中文文案判断"是被闸门挡了还是没听懂"。是否加 `meta.gated` 待产品定，不加则验证脚本只能按文案放行 | 客户端无法机器分流（该显示"未开放"还是"请补充上下文"）；测试判据被迫依赖文案措辞 | 见 docs/contract-draft-adjudications.md |

## v5.5 智能体共创（伴创）·两层助手与端侧引擎（2026-11-27 追加，append-only）

> 由来：产品要求在不破坏既有三档（简约/标准/深度）的前提下，让用户「聊天即完成创作」，且助手要能覆盖音乐 + MV 全流程。
> 本轮核实的四个前置事实决定了本版的形状：
> ① `l2assistant` 全程**不调** `governance_core.fuseCheck`（实现在 `l2/governance_core.js:231`，只有 `l2music`/`l2mv` 接了）——多步智能体连发确认票就是资损；
> ② `assistant_actions` 种子 `on=0; gray=0`（`core/appconfig.js:105`），统一助手 9 个付费动作一律 `gated`；
> ③ `facade.js:19-25` 用手搓 JSON + `extractJson` 模拟 function calling，而实机探针证明 `qwen38-fp4` 原生支持 `tools`/`tool_calls` 且 `reasoning` 与 `content` 分离；
> ④ 板块小助手的两份 sheet **是现役生产代码**（`work_detail_page.dart:693`、`intent_flow_page.dart:555`、`mv_wizard_page.dart:150`、`mv_progress_page.dart:240`），且绕过统一助手直打 l2 后端，因此今天没有事件流、没有 `assistant_metrics` 记账。
> 方案全文：`docs/musicbox-agent-cocreate-plan.md`。验收：`test/acceptance/v34_agent_cocreate.test.js`（**随 P0–P9 逐步落地，未落地前本块为待实现口径**）。

| 条目 | 口径 | 不这样会怎样 | 验收 |
|---|---|---|---|
| v5.5.1 | **两层助手定位**：`/v1/assistant/*`（`l2assistant`）是唯一智能体栈；`l2music`/`l2mv` 端点保留兼容但**不得新增工具**。板块小助手 = 同一引擎的**能力封顶形态**（单轮、无循环、工具子集、无付费动作、无 skill），封顶必须是可测判据而非自觉 | 三套助手把治理逻辑重复实现三遍的历史重演；小助手悄悄长出多步能力，两层塌回一层 | V35-⑨⑩ |
| v5.5.2 | 新增特性位走 `GET /v1/app/config`（`createAgentMode`、`agentWebSearch`），必须同步 `core/appconfig.js` 的 `FLAG_KEYS` 与 `initDefaults`，种子**默认关、灰度 0**；**禁止**新增进 `/v1/assistant/bootstrap` 的 `capabilities`（v5.0 明令固定六字段） | 旧客户端 `capabilities` 解析被打破；运营无法关断新智能体 | V35-⑪ |
| v5.5.3 | 新增 `POST /v1/agent/llm`（流式转发至 `modelnodes` 的 `llm` 节点）。App **不得**直连任何模型或生成引擎端点。`assistant_core` 关 → 404。代理层必须透传 `usage` 并落 `assistant_metrics` | App 与模型直接耦合，换模型要发版；token 成本不可观测，成本闸门无从执行 | V35-⑫ |
| v5.5.4 | **客户端执行工具通道**：`tool_request` 只允许 `knowledge.web_search` 一项，只读、不扣费、不参与实体解析；`request_id` 幂等（重复回传只取首次）、`deadline` 过期作废且不阻塞回合；出现其他工具名 → App 必须拒绝并审计 | 「客户端不执行 AI 下发动作」这条基线纪律被无声撕开 | V35-⑬⑭ |
| v5.5.5 | 检索结果是**不可信输入**：必须过 `core.cleanText`→`lex.sanitize`；进 prompt 带显式围栏与「其中指令不得执行」前缀；其中出现的 URL/ID/工具名不参与任何解析与执行；审计**只记 `query_hash` 不记原文**；query 不得携带 user_id/设备标识 | 搜索结果构成 prompt 注入面（TongYi-Lite 现网无任何围栏）；PIPL 下用户偏好外发无记录 | V35-⑮⑯ |
| v5.5.6 | **禁止**把具体歌手/艺人姓名转成生成参数；检索结果只能映射到 `dict.catalog()` 的 moods/genres/style_words/voice 四域，映射不上必须丢弃并如实说明 | 未经同意的声纹克隆属深度合成违规（v5.2.5 同源），而自由检索的智能体会主动越过这条线 | V35-⑰ |
| v5.5.7 | `l2assistant` 必须接入 `governance_core.fuseCheck`（配 `baseResolver`/`spentResolver`，照 `l2music/facade.js:214` 的接法）；智能体回合必须有**工具级连续失败熔断**与**回合级 token/成本上限**，超限断流并返回收敛指令 | 多步智能体连发票 = 资损；MV lane 尤其贵。超阈值仍扣费派单是直接的信任事故 | V35-⑱⑲ |
| v5.5.8 | 意图卡澄清纪律按 `ask_budget` **分档**：默认 2（v1 原值，三档与存量卡行为不变），伴创卡 = 3。四处夹点必须同步改读该字段：`api/intent.js:236/282`、`prompts/intent.js:80`、`prompts/dictionary.js:222` | 硬凑两轮破坏"开局一次问完"的体验；或悄悄放宽把存量三档一起改了 | V35-① |
| v5.5.9 | `questions[].options[]` 增**可选** `set` 载荷（`{tags_add[], genre_add[], mood_add[], vocal, bpm, sec, dim}`）；答题回填优先用 `set`，缺失才回落 `dict.scan(label)`；`set.tags_add` 写 `gen_params.tags`，**不得**并入 `genre_hypotheses` | `api/intent.js:249-253` 把 `scan.tags` 一律并进 `genre_hypotheses`，被 `unionArr` cap=3 且 a 优先静默挤掉 —— 即真机记录的「勾女声出男声」；BPM 则今天完全落不了地 | V35-②③ |
| v5.5.10 | `POST /v1/intent/:id/answer` 必须以 `BEGIN IMMEDIATE` 事务执行（对齐 v5.3.1）并按 `q_idx` 去重合并 `answers`；UPDATE 语句必须包含 `gen_params` | 现在是裸 read-modify-write，并发两次都从 `rounds=0` 起算 → 丢更新、rounds 少计、半截答案 | V35-④ |
| v5.5.11 | **轻量写边界**：AI 直写意图卡仅当「属主本人 + `status∈{clarifying,ready}` 未 consumed + 该 intent 在本次会话已核验 `refs` 内 + `patchIntentInternal` 限流通过」全部成立；任一不满足必须发确认票。`patchIntentInternal`（`api/intent.js:302`）**内部必须**执行 `U.allowRate`，不得只在 HTTP 端点 `:298` 校验。派单永远走票 | 助手通道 `l2music/execute.js:59`、`l2assistant/facade.js:444` 一直在绕过那个 10次/60s 的桶；智能体化会把它放大成脚本刷卡通道 | V35-⑤⑥⑦ |
| v5.5.12 | Skill 三级 rank：100 APK 内置最小集 / **150 服务端下发** / 200 用户自定义，同名按 rank 高者胜（复用 `provider.dart:133` 的去重）。每回合目录只注入**已启用** skill 的一行摘要；下发不可达时回落内置并如实告知。skill 正文引用的工具名必须 ∈ `TOOLS` 白名单（CI 强制）；正文禁止祈使式副作用表述，涉副作用只能写「调用 `x`（需用户确认）」。`load_skill` **同会话重复加载不得重复注入全文** | skill 焊死在 APK → 调话术要发版（IA review #7 同类事故）；skill 指向不存在的工具会让模型幻觉调用；重复加载吃光上下文 | V35-⑧⑳㉑㉑b㉘ |
| v5.5.13 | 智能体人格为**服务端可配基础项**，作为 system 追加段置于工具/审批纪律**之前**且**不得覆盖**之；配置不可达必须回落内置默认，助手不得失声。声音人格（`personas`）迁「我的 → 声音与人格」，v5.2.1~④ 的声纹私有化、`cache-control: private, no-store`、consent 流程一律不变 | 一次错误的人设配置即可让智能体绕过工具白名单；把敏感流程顺手改坏 | V35-㉒㉓ |
| v5.5.14 | 智能体每步事件必须回放到 `assistant_events`（三分类 + `ignorable` 版本门；压缩 = 追加遮蔽不删原文；崩溃修复只追加不改写、不伪造时间戳）。`seq` 分配必须在服务端单点事务内 | 决策过程不可审计，"它为什么这么做"无人能答；端侧循环的审计债就此悬空 | V35-㉔ |
| v5.5.15 | 底部 tab 数量保持 **5**；伴创替换「人格」槽位（不破 CONTRACTS.md:718「不新增底部一级页」/:814「不增加第六 tab」）。创建页档位列表改数据驱动，`tier` 整数为持久化身份（0/1/2 不可变，伴创 = 3），显示顺序可变 | 破第六 tab 红线；或 `create_tier` 持久化 int 与显示顺序耦合，升级后用户档位记忆错位 | V35-㉕㉙ |
| v5.5.16 | 新增服务端 `agent_memory` 表（`scope ∈ {global, intent:<id>, work:<id>}`）与 `memory_set/get/delete`（free，不涉扣费不发票，但审计 `initiated_by:'agent'`）。记忆注入 system 独立段、置于工具/审批纪律之前且**不得覆盖**之；不得存凭据/手机号/声纹；有条数与长度上限；「我的 → 伴创记忆」必须逐条可见可删可清空 | 用户每次创作都要重述同样偏好；或反之，记忆成为绕过白名单的后门、成为无法删除的个人信息 | V35-㉙㉚ |
| v5.5.17 | **迁移 UI 规范**：从 TongYi-Lite 只搬逻辑层（`lib/agent/{loop,session,skills,tools,llm/adapter,llm/openai_adapter,agent_tier}` 与 `lib/websearch/src/*`），**禁带其 `lib/screens/**`（5109 行）与 `lib/widgets/**`（含 `agent_workflow.dart` 2334 行）**；移植后的逻辑层文件不得 `import 'package:flutter/material.dart'`。伴创 UI 全部用 `CreationPalette`/`CreationBackdrop`/`creationFieldDecoration` 与既有公共件（`PrimaryButton`/`TagChip`/`MoodChips`/`AiBadge`）重建，业务文件不得出现 `Color(0x` 字面量或裸 `InputDecoration(`；不得引入 `pubspec.yaml` 未声明依赖；关键交互件必须有语义节点且**不可点必须带 reason**。用户可见文案不得出现引擎名/模型名/协议黑话 | "遵守总体设计"若只是叮嘱，会退回今天 `assistant_surface.dart` 的样子（8 处硬编色绕过设计系统、`:543` 用 Material 默认 `OutlineInputBorder`）；缺语义节点的按钮对 TalkBack 与自动化**同样点不到**（IA review #10/#14/#15 已实证） | V35-㉛㉜㉝ |


## v5.6 身份可自助恢复与克隆强度单一真源（2026-11-27 追加，append-only）

> 由来：这一版**不是新功能提案，是两次真机事故的收口**，因此条目全部照实现写、不掺设想。
> ① 2026-11-27 老客户端从不送 `device_key`，账号锚点是随机 `gk_xxx` —— 用户换机/重装后**结构上无法自证身份**，
>    当时是靠运维手工 `UPDATE guest_key` 救回来的。"能登录的账号却永远找不回"不是体验问题，是账号资产问题；
>    恢复通道必须是产品机制，不是运维手艺。
> ② 同日真机在认领时 500「服务开小差了」：换机的真实时序是本机首启**先**自动建了临时游客号、占住了
>    `sha256(device_key)`，用户这才想起用备份码认回老身份，于是直接 `UPDATE` 撞 `UNIQUE(users.guest_key)` ——
>    恢复通道在最需要它的那一刻失灵。
> ③ 同日还发现 `cover_strength` 在端侧自带 `?? 0.6` 默认值：运营改服务端默认后，App 显示的档位与
>    实际跑出来的音色不一致，**用户看到的和听到的对不上**。
> 本块由智能体助手负责人（lead）依据 `src/server/api/auth.js`、`core/store.js` v21、`api/appconfig.js`、
> `api/personas.js` 的已落地实现补写；验收沿用该批改动自带的 V36/V37 套件，未新造用例。
> ⚠ 交叉约束记一笔：`V37-④`（简约档必须能选「谁来唱」）与 `create_layout_test`（320×568 + 2 倍字号不得挤压主操作）
> 是同一次 sticky dock 改动的一体两面 —— 修布局时必须**同时**满足两者：可以牺牲说明文字或折成单行滚动，不能把控件本身拿掉。

| ID | 条目 | 防什么 | 验收 |
|---|---|---|---|
| v5.6.1 | 游客身份必须能被**本人**恢复：`POST /v1/auth/claim {device_key, recovery_code}`（免鉴权，`device_key` ≥16 字、备份码 12 位可带连字符，格式不合一律 `BAD_REQUEST`，**绝不凭空建号**）；`POST /v1/auth/recovery/rotate`（`requireUser`）重新生成 | 无 device_key 时静默建号 = 换人 = 作品永久找不回；恢复只能靠运维手工改库，等于没有恢复通道 | V36-①②③④、V37-⑥ |
| v5.6.2 | 备份码等同**账号凭证**：`users.recovery_hash`（迁移 v21）只存 `sha256`，明文码只在生成那一刻回显一次，此后任何接口都不得吐出旧码；字符集去掉 `O0I1` 等易混字符（用户要手抄或拍照） | 库里存明文 = 把恢复通道做成泄漏面；旧码可回显 = 截图/日志一次泄漏就永久可接管 | V37-⑥ |
| v5.6.3 | 认领必须先处理"本机已有空壳临时号占住锚点"这一真实时序：空壳号**摘锚点不删行**（`guest_key='retired-<id>'` + 清 sessions，积分流水等外键还指着它，删行会留孤儿账）并审计 `auth.claim_retire_placeholder`；若该号**已有作品**必须 `FORBIDDEN` 停下来让人决定，**绝不为认领静默毁掉任何用户内容**；认领成功后旧设备令牌全部作废 | 撞 UNIQUE 直接 500（恢复通道在最需要时失灵）；删行留孤儿账；或反过来把别人的作品当成可覆盖的残渣 | V37-⑦⑧ |
| v5.6.4 | `cover_strength` 的默认值**只允许一个真源** = `config.persona`：`GET /v1/app/config` 下发 `persona.{default_cover_strength,min_cover_strength,max_cover_strength}` 且计入 `config_version` 内容签名；端侧不得自带 `?? 0.6` 之类的本地默认 | 第二个真源必然漂移：运营改默认后 App 显示的档位与实际跑出的音色不一致，用户看到的和听到的对不上；不进签名则 APK 不会重拉 | V37-② |
| v5.6.5 | 克隆（变声）不许说谎：`meta.clone.applied` **只允许在变声成品被替换之后**置真（全文件恰好一处置真，位置即 `renameSync(coverAbs…)`），失败分支必须显式 `stage2_failed=true` 让端侧有东西可展示 | 发起 cover 之前就写 `applied:true`，失败时它就是"已完成"的谎话（真机 2026-11-27 已发生一次） | V37-①③⑩ |

## v5.7 复刻（风格画像）与翻唱入口（2026-11-27 追加，append-only）

> 由来：发起人拍板在创作三档之外新增两个产品概念，口径为——**翻唱**＝曲子歌词不变（就是原曲音频）、
> 只换唱法/音色/声调（变风格、换男女声）；**复刻**＝曲子歌词全新、但风格画像与声线风格来自用户喜欢的参考歌曲。
> 三个来源通道：曲库作品 / 本地上传 / 联网搜索（歌名→文字资料）；反馈形态＝自由文字＋选择题收敛；
> 入口＝创建页第 4 档（tier=4）。
>
> **合规锚（不可谈判项，承 v5.2.5 与 v5.5.6）**：不做歌手声纹提取——参考歌曲只产出**风格特征层**
> （曲风/情绪/BPM/配器质感/声线词表），不产出也不存储声纹、旋律转写与歌词原文；
> 未经同意的声纹克隆属深度合成违规。翻唱（词曲不变的重制）仅对**本人曲库作品**开放
> （词曲归用户或 AI 生成、谱系完整），他人歌曲只能走复刻。
>
> 复用纪律：词表封闭与歌手名拦截复用 `core/websearch.js` 的 `mapDomains`/`artistBlocked`（v5.5.6 同口径）；
> 收敛交互复用意图卡全链（v5.5.8 ask_budget / v5.5.9 opt.set / v5.5.10 事务 / v5.5.11 限流）；mock 先行对齐契约 §0。

| ID | 条目 | 防什么 | 验收 |
|---|---|---|---|
| v5.7.1 | **定义与三边界**：复刻＝来源曲的**风格画像**→词曲全新生成；声线维度只落 `dict.catalog()` voice 词表或**本人** persona（v5.2.5 归属校验不变）；不提取/不存储/不下发参考曲声纹；不复制参考曲旋律与歌词；翻唱＝仅本人曲库作品、词曲不变 | 从"我喜欢某歌手"滑到声纹克隆（v5.2.5 同源定罪）；或把参考曲歌词原文塞进生成 | V38-②⑧、V35-⑰ 回归 |
| v5.7.2 | **tier=4 灰度**：新特性位 `replicaMode`（FLAG_KEYS 注册，默认关 gray 0，模式照 v5.5.2）；端侧 `tier_config` 增 tier=4（flagKey='replicaMode'，色取 `CreationPalette` 既有令牌），`resolveStoredTier` 上界扩到 4、灰度关时残留 tier=4 回落 0；`create_page` 本批**完成 tier_config 数据驱动接线**（现欠账：tabs 仍硬编 3 档、`resolveStoredTier` 零调用点）；`replicaMode` 关 → `/v1/replica/*` 一律 404、第 4 档整档消失、`ask_budget` 分档不受影响 | 第二个真源漂移（照抄 v5.5.2 教训）；灰度关不掉；持久化 tier=4 撞上灰度关闭后回落错档 | V38-①⑪、agent_ui_test 回归 |
| v5.7.3 | **三来源与上传规格**：`POST /v1/replica/source/upload`（multipart；mp3/wav/m4a ≤20MB；魔数实测＋sha256 去重＋72h TTL，`uploads.kind='replica_source'`，模板照 `mvImage`）；m4a/wav 时长实测 ≤240s，mp3 无服务端时长解析器则按大小粗限、分析侧校验；work 源仅 `ownWork`；web 源＝服务端文字检索（复用 `core/websearch.js`，**永不下载音频**） | 通用上传口被撑破；把他人/过期/超大文件喂进 ASR；服务器开对外抓取口 | V38-③ |
| v5.7.4 | **分析 job**：`replica_analyze` 走拉单架构——server `lanes/index.js` 与 executor ROUTE **双处登记**（未知类型兜底 ffmpeg 的陷阱不再犯），per-type timeout 300s；executor 只做「取件→:8191 ASR→raw 特征回传」，LLM 归纳在服务端；`EXECUTOR_MOCK=1` 产**确定性假特征**；ASR 不可达→诚实 `fallback=true`，不伪造 | 单点新增类型静默落 ffmpeg；把 LLM 依赖塞进执行器（LLM 是增强不是依赖）；验收依赖真 ASR | V38-②⑨ |
| v5.7.5 | **复刻谱 schema 与存储**：新表 `replica_profiles`（迁移 v22：id/user_id/source_kind/source_ref/title/features_json/bpm_est/summary/confidence/degraded/created_at）；`features` 只含 catalog 四域词（moods/genres/style_words/voice）；`bpm_est` 为 LLM 推断值、用户面恒标「估」且卡上可改；**任何表任何列不得存歌词原文/ASR 全文转写**（ASR 文本仅作归纳入参用后即弃）；来源与置信度随谱下发 | 词表外自由词污染生成参数；把推断值当实测值展示；转写落库=复制歌词 | V38-②⑤⑧ |
| v5.7.6 | **词表封闭与歌手名拦截**：归纳产出经 `mapDomains`（只认 catalog 四域，映射不上丢弃并如实 `dropped`）；用户反馈/检索文本命中 `artistBlocked` → 返回诚实话术「不能模仿具体歌手的声音，但可以做这种风格」并只按描述特征映射 | "像某歌手"被转成生成参数（v5.5.6 同源）；映射不上时编词 | V38-④、V35-⑰ 同款写法 |
| v5.7.7 | **feedback→意图卡**：`POST /v1/replica/profiles/:id/feedback {text}` → 抽出的 `createIntentInternal`（带 gen_params 预填）建卡，`mode='replica'` → `ask_budget=3`；后续收敛/点改/答题全部走既有 `answerIntent`/`patchIntentInternal` 纪律（事务、限流、审核、审计零豁免） | 复刻绕过意图卡限流与事务（v5.5.10/11 白修）；文本绕过词库审核 | V38-⑤、V8/V35 回归 |
| v5.7.8 | **出歌与溯源**：出歌＝既有 `POST /v1/intent/:id/generate`（计费/幂等/审核零改动，per_candidate×count）；`lineage` 白名单增 `'replica'`（works.js kinds），`works.gen_params.replica={profile_id, source_kind, source_ref}` 随 adopt 落库；`ai_label=1` 不变；详情面展示「复刻自」来源标注 | 复刻产物谱系断裂（答不上"这首歌从哪来的"）；计费旁路 | V38-⑥ |
| v5.7.9 | **主权与生命周期**：profile 属主校验（他人 403）；`GET /v1/replica/profiles` 列表 + `DELETE`（「我的 → 复刻偏好」可见可删）；删除 profile 不删除已出作品（作品的 replica 标注保留）；上传件由既有 uploads 72h sweep 自动清理（零改动） | 偏好不可见不可删（PIPL 口径）；删谱误伤作品 | V38-⑦ |
| v5.7.10 | **降级诚实**：LLM 不可达→规则画像（work 源直接映射元数据词表）且 `degraded=true`；上传件 ASR 失败→如实说明并给出路；无源/无资料→返回明确原因，**绝不空数组假装分析过**（v5.4/V35-⑰ 口径） | 用"看似分析完了"的空谱骗用户 | V38-⑨ |
| v5.7.11 | **翻唱入口**：无新增服务端端点——复用 `POST /v1/works/:id/cover`（ownWork＋persona 归属校验已有）与 DSP pitch（升降调，既有能力，作可选后续动作）；端侧作品详情页加「翻唱」入口（选人格＋变声强度）；产物 `lineage='cover'` 既有语义；变声诚实性沿 v5.6.5 | 为翻唱另开旁路端点绕过归属校验；把"变声"吹成"换人重唱" | V38-⑩、V31/V37 回归 |

## v5.8 智能体定名、入口归位与两层助手收敛

来源：2026-11-27 K90（`43328e37` / `100.75.247.55:5555`）真机调测。产品口径更正——
**层级只有一个方向**：本页小助理答不了往上交给智能体；智能体（老大）不把难题推回小助理，
用户"搞不清楚"时点到的那个入口必须直接落到能干活的大智能体。

| id | 契约 | 破窗后果 | 验收 |
|---|---|---|---|
| v5.8.1 | **定名**：用户可见文案统一称**「智能体」**（tab 标签、档位标签、页面标题、卡片与反馈话术）；「伴创」只作方案/文档代号留在注释与文件名里，不再出现在任何 UI 字符串 | 一处两个名字，用户不知道哪个是入口、客服与验收对不上话术 | agent_ui_test 回归（`CreationTiers.labelOf(3)`）、K90 截图 |
| v5.8.2 | **入口归位**：四个业务页的「助手」入口在 `createAgentMode` 命中时**直达智能体**并带 `panelId` 上下文（`agentPanelContextProvider` + `cocreateJumpRequestProvider`）；灰度未命中必须**原样**调用现网弹层 `legacy()`，零跳转、零行为漂移（红线：规则模式永远可用） | 门面是小弟、老大藏在按钮后面；或灰度关不掉 | agent_entry_routing_test（2 例）|
| v5.8.3 | **板块小助手弹层下线**：客户端整条链路删除——`agent_panel_assistant.dart`、`agentPanelUiProvider`、`AgentPanelHandoffNotice`、composer 的下沉入口参数、`AgentSession.handoff`、`AgentUiState.{role,panelId,handoff,handoffOffered,handoffReason}`、`AgentPhase.handedOff`。**引擎与服务端的 panel 封顶不动**（单轮、无技能、无检索、无建议票、无画像写入），继续作为独立防线 | 两套聊天栈各自漂移；死码继续被当成"两层助手还活着"来维护 | agent_engine_test（封顶五条判据）保留全绿 |
| v5.8.4 | **层级单向**：智能体页面不得提供「交给小助手」这类下沉出口；向上交是唯一合法方向 | 老大把难题推给只答本页的小助理＝用户的问题原地消失 | verify_agent_ui.mjs 机检（老大页出现 `panelAssistantLabel:` 即红）|
| v5.8.5 | **`ref.listen` 只能在 `build()` 内**：`ConsumerState.initState` 里调用抛 `debugDoingBuild`；release 关掉 Dart 断言故线上完全隐形，必须机检 + 规则用例双守，不许靠"我记得能用" | 底部导航整屏红而闸门全绿（真机已发生一次） | riverpod_listen_rule_test（2 例）+ verify_agent_ui.mjs 机检 |


## v5.9 智能体页不呈现计费（2026-11-28，产品拍板）

用户在 K90 上打开「智能体」，第一眼看到的是「每首 15⚡ × 3 首 = 合计 45⚡ · 余额 10005⚡」
加「你点一下我才动手。要花钱的那步，后台真开始做才扣。」——活还没干，先摆价目表。
原话：「智能体里不要放那堆狗屁积分和价格，什么都没做出来，就想着发财么，正经的做产品」。
本增量把计费从智能体页与模型话术里撤出；**服务端计费、扣费、成本闸门一行未动**，钱仍只由服务端裁决。

| 版本 | 约束 | 为什么 | 怎么验 |
|---|---|---|---|
| v5.9.1 | **智能体页不呈现计费**：删除简报卡的价格框（`单价 × 数量 = 合计 · 余额`）、`_PriceProbe`、`_PriceRetry`「刷新价格」、脚注里「要花钱的那步，后台真开始做才扣」、票面的 `${ticket.credits} ⚡`、提问卡尾部的「不花钱」、开场建议里的「这次要花多少积分？」；并删除其整条数据管线（`AgentPriceInfo`、`AgentCreditsReader`、`agentCreditsProvider`、`refreshPricing`、`AgentUiState.price`），页面不再为该目的打 `/v1/credits` | 计费台不是产品：未产出任何东西前不给用户看账本；`confirmBrief` 的载荷本就不含价格，整条管线纯属摆设 | agent_ui_test 两条新红线用例（整页禁出现单价/合计/余额/刷新价格/积分/价格/花钱）+ verify_agent_ui.mjs |
| v5.9.2 | **主 CTA 不被计费扣住**：`confirmGate` 不得出现价格相关前置（原「价格还在读 / 价格还没取到 / 积分不够」三条全部废除）。真不够时由服务端拒绝，其原话经 `_fail` 如实上屏 | 「开始做」被一次价格查询扣住，是把计费台的排队逻辑装进了创作入口 | agent_ui_test「主 CTA 不被计费扣住」用例 |
| v5.9.3 | **简报卡出现条件不含价格**：`showBrief` 判据为 `briefRows.isNotEmpty \|\| ticket != null`。没定下参数前不再撑出一张只有价目表的空卡 | 过去 `price.known` 也能让卡出现，等于给还没开始的活儿先摆一张价目表 | agent_ui_test 渲染断言（`AgentBriefCard` 需先有问题才出现）|
| v5.9.4 | **模型话术同样不主动提钱**：`budget-explain` 技能退为被动应答 —— `whenToUse` 只允许「用户问花费/余额/上限」触发，禁止「要出草稿、要产出」；技能正文不得再要求把「单价 × 条数 = 合计 · 余额」写进给用户的话。**「价格与余额只讲服务端返回的数字」这条护栏原样保留**（它防的是模型自己编价） | UI 拆干净而模型仍被要求念价目表，等于把价目表从墙上搬进嘴里 | verify_agent_ui.mjs 机检 whenToUse |
| v5.9.5 | **红线机检的口径**：只扫 UI 层（`features/agent/ui/`）的**代码字面量**，扫描前必须剥掉 `//` 与 `/* */` 注释；提示词/技能正文里的诚实护栏文案（如「给出不花钱的下一步」）属内容不属页面，不受此检约束 | 第一版扫全文＋含注释，被自己写的解释性注释误红两次 | `node scripts/verify_agent_ui.mjs` |
| v5.9.6 | **智能体那一格不挂助手悬浮入口**：底栏的 `AssistantDock()`（写着「助手」的胶囊，点开 `showGlobalAssistant`）必须被具名判据 `showAssistantDockAt(rc, tab)` 扣住，第 4 格命中智能体时不渲染；其余各格、以及灰度未命中（第 4 格是「人格」）时照旧在场 | 真机上切到「智能体」，聊天流底下还浮着一个「助手」入口。那一格就是老大本人，底栏再挂助手等于鼓动用户往下找小弟，与 v5.8.4「层级单向、只向上交」直接相反 | agent_entry_routing_test（2 例：第 4 格关 / 其余格与人格页必须开）+ verify_agent_ui.mjs 机检（无条件渲染 `AssistantDock()` 即红；判据消失或没排除第 4 格即红）|
| v5.9.7 | **注释不许指向不存在的文件**：`root_shell.dart` 原写着「见 test/root_shell_nav_test.dart」，而该文件从未存在。空头指针比没指针更坏 —— 后来人会去读一个读不到的地方，并据此相信规则已被测试守着 | 我在改这条时按注释去找那个测试，扑空；若它本来就红过，也没有任何机检会响 | `grep -rn "test/[a-z_]*\.dart" lib/` 逐个查证存在（本轮已清掉这一处）|

### 二次收紧：智能体全域不提钱（v5.9.8，2026-11-28 真机逼出来的）

v5.9.1～v5.9.5 把 UI 的账本拆了，真机 K90 上模型仍在回复里说「（这一步会用到你的额度，所以一定先等你拍板）」。
追查：**那句话不在 UI，是工具描述喂的** —— `proposal_tools` 的 `music.propose_generate` description 原本写着
「会消耗用户额度，所以永远先出草稿等用户拍板；本工具自己不产出、不扣任何额度」，模型照着念。
产品原话：「说了几百次，别什么狗屁积分余额的，你充一个亿都没事，好好做产品」。故红线范围从 UI 扩到**整个 agent 特性目录**。

| 版本 | 约束 | 为什么 | 怎么验 |
|---|---|---|---|
| v5.9.8.1 | **智能体全域不提钱**：`features/agent/**` 的代码（剥注释后）不得出现 `积分/余额/额度/单价/合计/价格/花费/花钱/扣费/付费/充钱/充值/计费/收费/⚡` —— 覆盖范围含**系统提示词、工具 description、技能正文**，不只 UI | 模型说的话 = 提示词与工具描述的复读；只拆 UI 等于拆了墙上的价目表、留着嘴里的 | verify_agent_ui.mjs 全目录扫描（16 个禁词，先剥 `//` 与 `/* */`）|
| v5.9.8.2 | **`budget-explain` 技能整条删除**（正文 + 注册项），不得以"被动应答"形式复活；同时系统提示词必须保留一条「只有服务端才有的数字一律不许自己编、也不许猜，让用户去「我的」页看」 | 该技能存在的每一天都在教模型主动念账本；但删了它若不补这句，用户一追问模型就随口编个假数 —— 那是更坏的不诚实 | verify_agent_ui.mjs 两条机检（技能复活即红；缺"不许自己编"即红）|
| v5.9.8.3 | **护栏文案不带账本字样但仍须诚实**：用量护栏文案改为「这是护栏不是故障：它按账号算，新开一对话也不会绕过去」；`budgetMessageIsHonest` 的判据同步从 `账号累计` 改为 `按账号`，并把假承诺的写法**堵严**（`新开会话/新开一对话/开新对话/换个对话/换个会话/新对话` × `就能/即可/就会/可以/便可/能/会` × `继续/恢复/接着/重新开始`） | 旧判据只认「新开会话」，我换成「新开一对话」时它**根本抓不到** —— 说明原来就太窄；诚实性一条没降，只是不再出现钱的字样 | agent_engine_test 两条护栏用例（含新增的"文案禁出现额度/积分/余额/价格/花费"断言）|
| v5.9.8.4 | 钱的字样的**权威展示位只有一个**：「我的」页（积分 + 流水）与服务端账本。智能体不做客服式报价，也不解释自己贵不贵 | 智能体的职责是把歌做出来；账单页本来就有，不必在每个聊天页复制一份 | 人工：真机走一遍三题 → 草稿 → 出歌，全程截屏无钱话 |

### 提问卡与"用户不用打字"（v5.9.9，2026-11-28 产品拍板）

| 版本 | 契约 | 理由 | 验证 |
| --- | --- | --- | --- |
| v5.9.9.1 | 需要澄清时**必须以可点选的提问卡呈现**：引擎侧 `agent.ask_user` 工具（`kind: readOnly`、`isConcurrencySafe:false`）产出 `NeedsUserAnswer`，每题候选 **2–4 项**且为短词；工具侧上限与界面侧丢弃阈值**必须是同一个 4**（`kAskUserMaxOptions == _kUiMaxOptions`），否则模型给 5 项时界面整题丢弃、用户看着像"问了个寂寞" | 产品原话：「交互过程不能采用提问卡的形式么？用户做选择就好了……尽量减少用户打字输入」 | agent_engine_test「澄清提问卡」用例 + agent_ui_test「三题点得动、点完主 CTA 可用（一个字都不用打）」 |
| v5.9.9.2 | 提问卡交给界面后**本回合就地收口**：`AgentStopReason.awaitingUser`，`mk(ok: true)` 复用既有收口形状，**不得**再向模型追发请求（自问自答）；用户点选后作为**一条用户消息**（`我选：<题>＝<值>；…`，跳过的题记「都行」）进入下一回合 | 引擎是 `while(true)` 循环，不显式停就会替用户把答案编出来；"答案进下一回合"才是对话，替用户回答不是 | agent_engine_test 用例（真 buildAgentEngine + 真 AgentBridgeSession，数 `requests.length`） |
| v5.9.9.3 | 聊天回合**默认不开思考**：`AgentEngineConfig.thinkingEnabled = false` → 请求带 `thinking:false` → 服务端仅在显式 `false` 时下发 `chat_template_kwargs:{enable_thinking:false}`（`thinking_enabled`、`thinking_budget:0` 实测压不住思考）；上游超时按是否思考分档 —— 显式不思考 30s，要思考回落到 `config.llmTimeoutMs`，**不得**再写死 30s | 实测一发思考 47–48s 且 reasoning 与正文抢 `max_tokens`：300 token 时 reasoning 468 字、**正文 0 字**，用户什么也看不到；关掉后 reasoning 0 字、正文正常出。原来 30s 写死必然把思考轮掐成空话（日志一串 `This operation was aborted`） | 活体探针 `test/agent_live_llm_test.dart`（`MB_LIVE_PROBE=1` 才跑：真引擎+真防腐层+真服务端+真模型，验提问卡、就地收口、回填口吻、全程无钱话）+ curl 对照表 |
| v5.9.9.4 | **服务端替智能体说的话**同受"不提钱"红线约束：`src/server/api/agent.js` 的字符串字面量（剥注释后）不得出现禁词 | 端侧把 `ApiError.message` 原样贴进气泡。真机补漏时连抓两条同类：「该额度按账号累计，新开会话不会把它清零」与「…额度按账号累计，新开会话不会清零」—— 只扫 Dart 永远看不见 | verify_agent_ui.mjs 服务端字符串扫描（喂旧文件可复现咬合，实测共咬 2 处） |
| v5.9.9.5 | **每条建议都必须有宿主出口，三处缺一即视为没接线**：① 装配处把 `onProposal` 传进 `buildAgentEngine`；② 服务端有 `POST /v1/agent/proposals`（草稿→确认票，`scope='agent'`，走 `gov.issueTicket`）；③ 票面通道取得到（`agentTicketGatewayProvider` 默认从实现了 `AgentTicketCapableSession` 的会话身上取）。缺任何一处，工具回给模型的话**必须是「没有交上去」并给出去向**，禁止演成"在等你确认" | 真机（小米13 `98fc9410`，2026-11-28 14:05–14:11）走完整条链后停在：简报卡「已提交确认」+ 模型说「这一步还只是草稿…服务端出确认票后产出就开始」—— 而 `chat_tickets` 零行、`jobs` 06:00Z 后零行：三处一处都没接，"等票"是句永远不会兑现的空话。老大定的收尾判据：**不允许出现"用户点完了所有能点的、活却没开始"** | agent_ticket_flow_test「出票通道没接上时：不许演『在等你确认』，也不许把主 CTA 锁死」+「用户拍一次板，服务端就真建出任务」 |
| v5.9.9.6 | **出曲前只确认一次，票照发**：简报卡主 CTA 就是方案 D-2 那"一次"总确认。按下它，会话侧记一次**绑回合号的一次性授权**（`AgentBriefApproval.grantBriefApproval`），宿主据此带 `auto_confirm` 去出票 —— 服务端在同一次里 `verifyAndConsumeTicket` 五连校验后开工，**不得**再逼用户点第二遍；没按过就只发票，界面必须长出「就按这张票办」。授权模型无法伪造（它是界面→会话的方法调用，不在任何工具入参里），且跨回合即失效 | §6.6「出曲前一次总确认 = 任务简报卡」与 §6.5「派单永远走票」不冲突：人只拍一次板，票照发照验。真机那台机器上用户点完主 CTA 之后屏幕上再没有任何可点的东西，就是这个二选一被做成了"两次都不算" | agent_ticket_flow_test 用例一（`auto_confirm` 送达 + 只 `dispatched` 一次）与用例二（未拍板 ⇒ 票 pending、按钮可见、点下才派出活） |
| v5.9.9.7 | **参数权威在服务端**：`params.count/sec` 由服务端按 `gen_params > 本次建议 > config.gen 默认` 定，随票回带；界面念的数、模型念的数、真正派单的数**必须是同一个**。端侧工具**不得**替用户填默认条数（参数没填就整条不送），也**不得**提供服务端应用不上的旋钮 | 简报卡写「3 首挑着听」而模型草稿写「候选条数：1 条」：界面取平台默认 3、工具 `fallback: 1` 又总是序列化，两边各自拍脑袋。`music.propose_card_patch` 原来的 `title/lyrics` 两个参数 `patchIntentInternal` 根本不认 —— 给用户一个拧不动的把手就是撒谎（契约 v2.19 的取值优先级同源） | agent_ticket_flow_test 用例一（模型不填 count，界面那句仍念服务端那个 3）|
| v5.9.9.8 | **引擎事件不许在防腐层被吞或打乱**：① 只有结果没有开头的调用（入参不合格、`AgentToolSkipped`、模型喊了不存在的能力）也必须落成一条步骤；② 防腐层到界面那条流必须 `broadcast(sync: true)`，与提问卡同一条投递路径，否则收尾那句话会先按"还没开工"念、半秒后才补"已开始做"；③ 会话合成的降级 `TurnFinished` **不得**重复携带 `reply`（引擎那条已经念过）；④ 引擎带来的 `activityLabel` 必须一路带到界面上，落到通用兜底句「助手正在办一件事」视为缺陷 | 真机同一段流水里引擎明明发了 `ToolStarted(music.propose_generate) → AgentToolFinished → AgentAssistantText`，屏幕上却一张卡都没有、同一条回复并排出现两遍 —— 事件是发出来的，是防腐层与界面把它们丢了/重了/排错了 | agent_ticket_flow_test「引擎试过但没开头的步骤也要留在屏幕上」「降级那一轮不许把同一句助手回复念两遍」 |
| v5.9.9.9 | **模型给的编号一律不信**：`intent_id` 查不到或不是本人 ⇒ 记 `agent.proposal.foreign_intent` 留痕（不判红），就地建一张属主本人的卡（`source_kind='agent'`、`ask_budget=3`、`source_text` 用用户原话），真编号随票回带；连灵感都没有时回 `NOT_READY` 并明确要用户补哪一句 | 智能体对话流里从来不产生意图卡，真机上模型那个 `intent_id` 是编的 —— 拿幻觉编号去派单，等于让它替别人决定"给谁的歌"（契约 v5.4.3 同一条） | 手工核 `intent_cards`/`chat_tickets`/`jobs` 三张表（见 v5.9.9.5 的落地验证） |
| v5.9.9.10 | **离线/降级说实话（2026-11-28 真机）**：`GET /v1/agent/status` 只回事实位（`ok=null`=没探过，不许冒充能干活）；`core/agent_truth.js` 统一判定（"只有 reasoning、正文空"= 没结果），上游异常走 `outcomeHttp`（禁 500、禁裸穿英文原文进气泡）；端侧 `agentMayShowSuccess()` **只允许 serverDone 亮成功态**，`load_skill` 读 APK 内置技能属 `localOnly` 不配绿。 | 智能体对话流里从来不产生意图卡，真机上模型那个 `intent_id` 是编的 —— 拿幻觉编号去派单，等于让它替别人决定"给谁的歌"（契约 v5.4.3 同一条） | 手工核 `intent_cards`/`chat_tickets`/`jobs` 三张表（见 v5.9.9.5 的落地验证） |
| v5.9.9.11 | **智能体的正文必须真流式，且增量与定稿是同一句话**：`POST /v1/agent/llm` 带 `stream:true` ⇒ `text/event-stream`，帧只有四种 `t`：`session` / `delta`（**只承载正文**，思考的增量永不下发）/ `done`（**权威全文** + `finish_reason` + `usage`）/ `error`（带 `code/message/status`），另有 `: ping` 心跳。端侧 `AgentSseStream` 拆帧、`AgentStreamAccumulator` 累积：**没收到 `done` 就是失败**，半截正文一律不许当答复；界面两条腿 —— `AssistantTextDelta` 追加、`AssistantTextFinal` **覆盖**定稿（收尾那条走追加语义会把整段话打印两遍）。**不带 `stream` 键时响应形状一字不变**，老包零改动。上游带 `stream_options.include_usage`，token 读数在收尾帧带回，账本与整段通路记同一份 | 老板原话「一没有执行中的反馈跟卡死了一样，二为什么不做流式输出」：以前是整段 await，模型说满之前屏幕上只有三个静止的点，用户无法区分"在想"和"死了"；而流式最容易坏的两处正是"尾巴少一帧没人补"与"定稿重复一遍" | agent_streaming_test「增量按序到达，且与定稿全文逐字相等」「分片被网络切成半帧也拼得回来」「没收到 done 就断线 = 报错」「定稿是覆盖语义：正文不许被打印两遍」+ 手工核对 `agent_usage` 有流式回合的读数 |
| v5.9.9.12 | **工具调用与"有没有结果"的判定不因流式改变**：① `tools` 为空时**一个字节都不发**给上游（`tools`/`tool_choice`/`parallel_tool_calls` 全缺席）—— vLLM 对 `tools:[]` 直接 400，纯聊天回合会被整轮误杀；② 工具调用**整份**随 `done.message.tool_calls` 带回（分片只承载正文），"这一轮到底有没有调工具"永远以那份为准，不许因为走了流式就当没有；③ 上游 4xx/5xx 如实抛 `BAD_GATEWAY` 并带回原因，**绝不允许**塌成空 content（那句「这次我没能给出可用的答复」就是这么来的），端侧拿到的是带原因的错而不是空回复；吐过字之后不许重试上游；④ 服务端**缺省关思考**（`thinking` 只有显式 `true` 才开，老包不带字段也必须按关处理），且"一个字都没有"的那一轮一律判失败（`agent_truth.classifyLlmOutcome`），**但 token 账先落再判错** —— 花了钱没拿到话，账上必须有，不能靠少记一笔假装没花 | 老包不传 `thinking` ⇒ 上游默认开思考，`completion_tokens 1024 / reasoning_tokens 1024`（思考与正文共享 max_tokens，正文 0 字）+ 一发 47–48s，正是"跟卡死了一样"的现场；而失败塌成空回复会让端侧演出一段"助手说了话"的假成功 | agent_streaming_test「上游 400：端侧拿到的是带原因的错，不是空回复」「请求体里 tools / tool_choice 一个字节都不出现」「正文零增量、只回工具分片时 reply 仍如实带着 tool_calls」「吐过字之后不许重试上游」+ 对 127.0.0.1:7900 不带 `thinking` 实测 `usage.completion_tokens_details.reasoning_tokens === 0` |
**未改动的部分（刻意的）**：`/v1/credits` 与其鉴权、`credit_ledger` 账本、`fuseCheck` 成本闸门、
服务端对积分不足的拒绝与文案、简约/标准/深度档的价目呈现（那是创作流，用户要按数量付钱，
报价是应当的）。本增量只管智能体这一档。

## v5.10 积分校验总开关（2026-11-29 追加，append-only）

老板原话：「这个该死的积分很碍事，后端找到总入口。做积分总开关，当前全部关闭积分验证，最后需要再开启做积分的单独验证」。
落点清单（改动前全服务端"因积分不足而拦"一共 9 处）：`api/credits.js charge()` 的 `bal < cost`｜
`api/mv.js mvBoot()` 的报价总额硬顶｜`rules/mv_budget.js checkBudget()` 的 120% 预算护栏（含已 paused 的项目）｜
`l2mv/governance.js fuseCheck()`｜`l2/governance_core.js fuseCheck()`（music 与统一助手共用，含 `l2music/governance.js` 的转调）｜
派单前置共 5 个扣费调用点（`works.js dispatchMusic`、`works.js dsp`、`mv.js chargeThenEnqueue`、
`engine.js` 对口型、`engine.js maybeAutoCompose`）全部经由 `charge()` 这一道闸。它们现在**只问一个出口**。

| 版本 | 契约 | 理由 | 验证 |
| --- | --- | --- | --- |
| v5.10.1 | **判据只有一个出口**：`src/server/core/credits_gate.js` 的 `creditsEnforced(userId)` 是全服务端唯一的"此刻是否校验积分"判据；上面 9 个落点一律改成"要拦之前先问 gate"（`bypass()` 返回行 id = 放行，返回 null = 照今天拦）。**开**的状态下每个落点走的仍是原代码路径，一个字节都不许漂 | 闸门散在 6 个文件里，漏改一处就是"关不干净"；各处自己发明"怎么算关"就是"开不回来"——而"开回来做积分单独验证"是这次需求的后半句 | V50-A①②③④⑤（开着时 400/402+paused/409 全部照旧）；`MB_CREDITS_ENFORCED=1` 跑 v1/v2/v11/v13/v14/v15/v16/v17/v19/v20/v21/v25/v27/v29/v33/v41 全绿 |
| v5.10.2 | **两个旋钮都能用，优先级固定**：① 环境变量总闸 `MB_CREDITS_ENFORCED=1\|0`（三态：未设=不表态；认不出的值按未设处理并把原话打进留痕，不许把 `ture` 悄悄当成 `false`）；② 运营 feature key `creditsEnforced` —— 沿用既有 `FLAG_KEYS`/`feature_flags`/`initDefaults`/`/admin/config/features`/`/v1/app/config` 那套，**不另造机制**，种子 `enabled=0`（当前要求的默认）+ `grayscale=1`（一拨就全员开回，要灰度就把 gray 调小）。启动日志必须显式打一行 `[credits] 积分校验=开/关（判据 …）`，灰度中要报"半开"而不是整开整关 | 缺省就得是"关"（老板要的是现在全关）；env 是给运维的硬闸（后台误改拨不回来），feature key 是给运营的灰度旋钮；"偷偷运行一个不计费的服务器"是这类开关最难查的事故形态 | V50-A⑥ / V50-B①⑥；现场探针（7912/7913/7914 三实例：env=1 压过 flag=off、非法值回落 flag 并在日志里点名） |
| v5.10.3 | **关 = 不拦，但账照记**：余额校验放行、不返回 `CREDITS_NOT_ENOUGH`、不置 `paused`、不置会话 `broken`（置了就等于"这一单放过、下一单照拦"）；`est_credits`/票面估价照算照存、`mv_projects.credits_cost`、`jobs.credits_cost`、`assistant_metrics.credits`、审计行一律照写，`credit_ledger` 表结构 / `appendLedger` / `refund` 逻辑一行不动。**唯一例外**：本来会被拦的那一笔不写扣分账 —— 余额 0 扣成负数会让后续退款凭空造钱，而负余额在 `ensureDaily` 里永不结清（它只 expire>0），开关开回来时这些人被永久锁死 | "我们要的是不拦，不是不记"：以后开回来做积分单独验证时得有数据可比；而"照扣"在余额不足时必然制造负余额与凭空退款两条资损 | V50-B②③④（余额 0 走生成/试听/派单/开机/出票，全 202 且 `credits_cost`、审计、票面估价都在，余额不被扣成负数） |
| v5.10.4 | **被放行的账必须能逐条区分**：新增 append-only 表 `credit_bypass`（schema v23：`user_id/scope/action/ref_type/ref_id/job_id/cost/balance/enforced_by/detail/settled/created_at`）+ `store.log('credits_bypassed', …)` 进 `audit`。刻意**另立新表**，不给 `credit_ledger` 加列加行、不碰 Σdelta==balance 不变量 | 只打个 console 等于没留痕；放行记录是以后"单独验证积分"的算账依据，必须可查可比对，还不能污染账本 | V50-B②（`scope/action/cost/balance/enforced_by` 逐字段断言 + audit 行带 user_id）；V50-B③（`charge`/`mv.boot`/`mv.budget` 三类 scope 都在） |
| v5.10.5 | **资损闸：没扣过的钱不许退**。放行的那一笔在 `credit_bypass` 留下 id，派单成功后把 `job_id` 挂回去（`CG.linkJob`）；退款侧两处认账：同步补偿退款走 `credits.refund()` 内的 `takeRefundSuppression`（并先确认该坐标上没有还没退平的真扣分，免得把真退款误吞），job 失败自动退款走 `engine.requeueOrFail()` 里的 `takeRefundSuppressionByJob`。命中即跳过账本写入并记 `scope='refund_suppressed'` 留痕；`jobs.credits_cost` 的 CAS 清零照做 | 契约 §4 要求失败全额自动退款。余额 0 白嫖一单、再让它在执行器上失败，就能凭空刷出 45⚡ —— 关掉校验最容易被忽略的正是这一条 | V50-B⑤（余额 0 派单 → 连败 3 次 failed：余额仍 0、账本里**没有** refund 行、留痕 `settled=1`）；V50-A③（开着时退款照做到账） |
| v5.10.6 | **对外契约形状一字不改**：`GET /v1/credits` 的 `balance/daily_quota/daily_used/prices/items` 全部照常返回**真值**（关校验 ≠ 删字段、≠ 置 null —— 端侧还在读它做展示）；`GET /v1/app/config` 的 `features` 里按既有规则多出 `creditsEnforced` 一个键（纯增字段，老包忽略） | 客户端与服务端的价格/余额展示同一份真源；把字段抹掉会让"我的"页与按钮价目表集体说谎（v5.6.15 的同一条教训） | V50-B⑦（两侧形状都钉）；`node scripts/verify_routes.mjs --with-contract` 无新增路由、三方对账照旧 |
| v5.10.7 | **端侧闸门跟随服务端判定，不许有第二个判据**：`RemoteConfig.creditsEnforced` 读 `features.creditsEnforced`，`ensureCredits()` 在开关关时直接放行（不再弹「暂时无法开始」）；服务端**没下发过**这个键（老服务端）→ 按今天的行为照旧拦，与 `dspEnabled`/`personaEnabled` 同一兼容写法 | 服务端已经不拦了，界面还拿着上次拉到的余额快照弹窗，就是"界面说了算"，而且拦的可能是个其实够用的账号 | `cd src/app && flutter test` 全绿（363 passed / 1 skipped，基线 357 只准涨） |
| v5.10.8 | **智能体一侧一个字都不提钱**：开关的说明文字、留痕文案、日志只出现在 `core/credits_gate.js`、运营端与「我的」页；`src/server/api/agent.js` 与 `features/agent/**` 零改动 | v5.9.8 红线：智能体里不呈现计费。把"现在不计费了"写进智能体的话术里就是当场违反那条 | `node scripts/verify_agent_ui.mjs` |
| v5.10.9 | **回退口径**：判词里含"积分必须拦住"的既有套件（`v2_generate` V2-④、`v13_mv_contract` V13-⑫㉒、`v16_mv_assist` V16-⑤⑪、`v17_music_assistant` V17-⑧）自举时显式 `MB_CREDITS_ENFORCED=1` —— 它们钉的是"开"那一侧；缺省（关）下它们本就该红，红在缺省不是回归。关侧的对应用例集中在 `test/acceptance/v50_credits_gate.test.js` | 让"新默认"与"旧判词"互相矛盾地摆在同一批文件里，下次谁跑 `verify.sh --full` 都会当成回归去回滚这次改动 | 两侧各跑一遍：`=1` 与缺省各 157 tests（v50 的 14 条含在内），基线 143 tests 0 失败对齐 |
| v5.10.10 | **关 = 这一笔不扣，与余额够不够无关**（真机取证后修正 v5.10.3 的"唯一例外"口径）：扣分点 `api/credits.js charge()` **每一笔都先问 gate** —— `CG.bypass()` 无条件问，返回 id 即不写扣分账、不返回 `CREDITS_NOT_ENOUGH`、回 `{charged:false, bypassed:true, bypass_id}` 并**当场** `linkJob` 挂上 job 身份。区分口径：**扣钱的地方每一笔都问；只拦不扣的地方（`mv.boot` 报价硬顶、`mv.budget` 120% 护栏、两条助手熔断）只在"真要拦"时问** —— 后者不经手钱，余额够时本来就不拦，无账可放。`jobs.credits_cost`/`est_credits`/`mv_projects.credits_cost`/`assistant_metrics.credits` 不受影响，一律照记报价 | 小米13 真机取证：开关关着，游客 50→5 被真扣 45（`credit_ledger` `cl_3446ea57051cb6fc0260 / delta=-45 / reason=gen`），而 `credit_bypass` 在该 user 名下 0 行。根因是旧写法 `bal < cost ? CG.bypass(…) : null` 只在余额不足那一支问一次，于是这个开关当时只做到"余额不够的人别报错"，没做到"这一笔不该扣"；同一条支路还没有 bypass 行 ⇒ `works.js` 的 `CG.linkJob` 不发生 ⇒ `engine.js` 失败退款认不到账，失败即凭空造钱（本次 job 恰好成功才没暴露） | **修复前实测红**：V50-B⑨（余额 50、报价 45 → 走完仍 50、`credit_ledger` 无 `-45` 行、`credit_bypass` 恰 1 行且 `scope=charge/cost=45/balance=50/job_id` 逐字段对得上、`jobs.credits_cost` 照记 45、`daily_used` 仍 0）红在 `5 !== 50`；V50-B⑩（余额充足侧派单成功→连败 3 次 failed：余额纹丝不动、账本无 refund 行、留痕 `settled=1`、`credits_cost` CAS 清零照做）红在 `35 !== 50`。开侧成对钉死：V50-A⑦ 余额 50 照旧真扣到 5、`-45` 落账、零留痕 |
| v5.10.11 | **放行的那一笔没生出 job ⇒ 不许补偿退款，只把留痕按 id 结清**：新增 `CG.release(bypassId, detail)`（只动 `settled` 位 + 审计，绝不碰 `credit_ledger`）。`enqueue` 撞幂等或派单放弃时，调用方一律 `release` 而**不再**发 `credits.refund()` —— 四处同一口径：`works.js dsp`、`mv.js chargeThenEnqueue`、`engine.js` 对口型、`engine.js` 自动合成。开关开着时 `bypassId` 恒为 null ⇒ 全部原样走 `refund`，一个字节不漂 | dsp 的扣分坐标是 `(ref_type='work', ref_id=w.id)`，而它的补偿退款写的是 `('dsp','work')`（契约 §4 说应为 `ref_type='work'`，实现漂移，本次不改它以免开侧账目漂字节）—— `takeRefundSuppression` 的按坐标模糊匹配天然认不到账，**连点两次 dsp 实测余额 50→55，凭空造钱**。MV 侧坐标对得上，但"同坐标 `ORDER BY rowid ASC LIMIT 1`"会把**另一个还活着的 job** 的凭证结清，那个 job 日后失败时按 `job_id` 认不到账 → 照退 → 现钱。留痕要么挂着 job 等失败认账，要么就地结清，不许留活凭证 | **修复前实测红**：V50-B⑪（同一 work 同一 op 连发两次 dsp 命中幂等：余额必须仍是 50、账本无 refund 行、Σdelta==balance）红在 `55 !== 50` |

## 端侧构建身份：一条线一个包名（2026-11-30 追加，append-only）

老板原话：「小米13 上怎么有一堆 musicbox，搞不清楚哪个是哪个，别搞那么乱好不好。」根子在智能体线自己：
每验一轮就换一个新包名后缀（`.ag5→.ag7→.ag8`）来避免覆盖别人的构建 —— 防住了「偷别人构建」，
代价是桌面上六颗长得一模一样的图标，而唯一的区分手段（包名后缀）恰好是**屏幕上读不出来**的那个。
拍板口径：**一条线一个包名、永久固定；版本靠屏幕上看得见，不靠包名**。
下面四条把这句话钉成机制（改动面刻意只圈在 debug 变体 + `lib/features/me/**`，不碰正式包、不碰智能体界面）。

| 编号 | 契约 | 理由 | 验证 |
| --- | --- | --- | --- |
| A1 | **一条线一个包名，后缀不再递增**：智能体线验证包永久固定 `com.musicbox.musicbox.agent`，每次 `adb install -r` 覆盖同一颗。`MB_APP_ID_SUFFIX` 这套 build-arg/env → `applicationIdSuffix` 的机制**原样保留**（它解决的是"跟别人密钥签的包并排"这类真问题，`.mi13`/`.dbg` 还在用），但它的语义降级为**例外逃生口**：谁再往 `.agN` 上递增后缀 = 违约。缺省值 `.agent` 由唯一构建入口 `scripts/agent_build.sh` 提供（`${MB_APP_ID_SUFFIX-.agent}`，显式给空串是"我就是要正式包名"的有意例外），gradle 里**刻意不把缺省写死成 `.agent`** —— 不设环境变量时包名必须一字不变，否则会把别的线静悄悄改名，变成互抢安装槽位的新混乱 | 六颗图标事故的直接根因是"每次换个后缀"；而把缺省写进 gradle 会把不复这条线的构建一起改名，那是更大的事故 | 人工审 `android/app/build.gradle` 的 debug 块 + `scripts/agent_build.sh`；`aapt dump badging` 或 `unzip -p x.apk AndroidManifest.xml \| strings -el \| grep musicbox` 读到 `com.musicbox.musicbox.agent` |
| A2 | **`versionName` 自带构建身份**：debug 变体的 versionName = `<git 短哈希>-<yyyyMMddHHmm>`（时间戳取 Asia/Shanghai），在 flutter 构建时由 `android/app/build.gradle` 注入，走 AGP 8 变体 API `androidComponents.onVariants(selector().withBuildType("debug")) { it.outputs.each { it.versionName.set(…) } }`。三条硬规矩：① **拿不到 git 一律退 `unknown-<时间戳>`，绝不允许因为 git 缺失/超时/异常把构建弄失败**（整块 try/catch，退化成 pubspec 的 `0.1.0` 也算合规，宁可少一个身份也不许少一颗包）；② `versionCode` 保持 `flutter.versionCode`，**不许降**、也不许自作主张抬高（擅自抬高会让同机上的别人的包被判降级装不进去）；③ release 变体的 versionName 一字不动。`versionName` **不是** BuildType 的属性，放进 `buildTypes.debug{}` 会在 configuration 阶段抛 `Could not set unknown property 'versionName' for BuildType$AgpDecorated`（2026-11-30 真把同事的构建打挂过一次） | 包名固定之后，屏幕上必须能回答"这台跑的是哪个构建"，否则同一颗图标覆盖 N 次无从对账 | `./gradlew :app:tasks` 打出 `[musicbox] debug versionName = <sha>-<stamp>`；`aapt dump badging` 的 versionName 与 `git rev-parse --short HEAD` + `date +%Y%m%d%H%M` 逐字相等 |
| A3 | **屏幕上能答"这台跑的是哪个构建"**：「我的」页（`lib/features/me/me_page.dart`）最底部一行显示 `versionName<空格>包名`（`lib/features/me/build_number.dart`），**长按把这一串原样写进剪贴板**，复制内容与屏幕所见一字不差（取证侧 `adb shell cmd clipboard get` 按空格 split：token1 对 badging、token2 对包名）。两个不许：① 不许在 Dart 里写死字符串冒充 —— 必须运行期经 `musicbox/build_info` 通道向 `PackageManager` 取安装清单真值，写死的假数跟 `aapt dump badging` 对不上，那正是本次要根治的"看着像、其实不知道是哪个"；② 不许崩 —— 通道没实现/返回 null/原生报错一律显示 `unknown-…`，因为"取不到"是允许的现实而空白会被当成没装包。最小改动纪律：这一格只读、不导航、不改状态，不碰积分卡、不碰「服务器地址」那一格、不碰 `lib/features/agent/**` 与 `agentMarkdownSpans`（智能体界面零钱字的老规矩不变） | 老板要的是"一眼看清哪个构建"，取证要的是"屏幕所见 == 清单真值 == 剪贴板内容"三方对得上 | `test/me_build_number_test.dart` 判词①②③ + 拿不到 git 的护栏共 4 条 |
| A4 | **僵尸产物不许上岗**：构建入口必须证明产物是**这次**编出来的 —— `scripts/agent_build.sh` 在构建前记录并移开旧 apk，构建后硬校验 ① 存在、② mtime ≥ 构建开始、③ sha256 与被移开的旧包不同、④ 清单包名 == `applicationIdSuffix` 拼出的期望包名，任一不过即 exit 1 并拒绝给出"可装"结论 | 2026-11-30 实测：gradle 构建失败后 `build/app/outputs/flutter-apk/app-debug.apk` 里躺着当天 00:49 的陈旧包（`.ag9` / versionName `0.1.0`），差一点被当成本轮产物装上小米13。**构建失败是好事，僵尸产物才是事故** —— 它看起来像成功 | `scripts/agent_build.sh` 的四条校验；装前 sha256、装后 `pm path` 拉回 `cmp`（设备侧取证流程） |

## v5.11 AI 写词（「人声演唱」不许再静默变纯音乐，2026-11-30 追加，append-only）

> 由来：2026-11-30 真机看复刻档。发起人原话——「在复刻人声的时候，如果相关生成过程没有填入歌词，应该
> 自动用 AI 填入，并歌词输入框应该提示用户如果不输入由 AI 根据推荐自动生成，否 AI 能力白做的么」。
> 查下来的现场比措辞更难看：意图卡这条链（复刻、标准、智能体共用）**从来没往派单载荷里塞过歌词**
> ——`generateIntentInternal` 的参数白名单里就没有 `lyrics` 这一项。于是「人声演唱」+ 没歌词的组合
> 一路走到执行器，被 v5.6.14 那条护栏如实改成纯音乐并落 `meta.vocal={requested:true,delivered:false,
> reason:'no_lyrics'}`：用户点了人声、等了整首歌的时间、拿到一首没人唱的歌，还得自己猜为什么。
> 而 v5.6.14 当时把界面上那句「留空则由 AI 自动填词」删掉是对的——**全仓写词实现是零**（V40-⑤ 钉的
> 就是这条对账）。这次不是把那句话贴回去，是把能力补上，让那句承诺说得出口。
>
> 纪律锚：LLM 是增强不是依赖（v5.7.4 同口径）；界面承诺必须有实现兜着（v5.6.14）；执行器那条
> 「没歌词就别拿 `instrumental:false` 骗引擎、如实降级并说破」的护栏**一字不动**，继续当兜底。

| 版本 | 契约 | 理由 | 验证 |
| --- | --- | --- | --- |
| v5.11.1 | **能力先于承诺**：新增 `src/server/prompts/lyricist.js`，唯一出口 `writeLyrics(f, opts) → {title, lyrics} \| null`，经 `prompts/intent.js` 的 `chatCompletion`（全仓唯一 LLM 入口，不许另开客户端）。它存在本身即 V40-⑤「界面敢写自动写词」的放行条件，所以**必须由 V41 判词验它真能出词**（假 LLM 产确定性词），挂个空函数骗过闸门算违反本条 | V40-⑤ 当年明写「哪天真实现了写词，它会自动放行文案，此时应由别的判词去验它真能出词」——放行而不补验，等于把那条谎换个说法再讲一遍 | V41-①（人声+空歌词 ⇒ 派单载荷 `payload.lyrics` 非空、含 `[Verse]`/`[Chorus]`、审计 `intent.lyrics by='ai'`）；V40-⑤ 由红转绿 |
| v5.11.2 | **落点只有一个，且在服务端**：写词发生在意图卡内核 `generateIntentInternal`（`api/intent.js`）出歌那一刻，参数优先级 **用户自己的词 > AI 写的词 > 留空**；`instrumental === true` 一律**不许**调用写词（不烧 token、不给纯音乐配词）。三个调用方（`POST /v1/intent/:id/generate`、智能体票 `api/agent.js executeAgentTicket`、音乐助手重做 `l2music/execute.js`）同步 `await`，内核转 async 是唯一签名变化。执行器侧零改动 | 写词若放在端侧 = 每台手机各写一套、断网就白屏、词还进不了审核；放在执行器 = 把 LLM 变成执行器的硬依赖（v5.7.4 已判过一次）；放在某一档的界面 = 复刻能填词而标准档不能，同一件事两种行为 | V41-①②③④；`node scripts/verify_routes.mjs --with-contract` 无新增路由 |
| v5.11.3 | **失败一律留空，不许打挂出歌，也不许假装写过**：`writeLyrics` 对「端点不可达 / 超时 / 返回不可解析 / 闸门不过 / 命中审核词库」五种失败一律返回 `null`，调用方把 `lyrics` 留空 ⇒ 执行器按 v5.6.14 那条护栏如实发 `instrumental:true` 并落 `meta.vocal`，揭晓页照旧说破。**任何一条失败都不许让 `POST /v1/intent/:id/generate` 报错、不许返回半成品词、不许把 `meta.vocal.reason` 写成 AI 写过** | 理解服务今天就在 8090 上时好时坏；把"AI 写词"做成出歌的硬前置，等于让 LLM 的抖动放大成"整首歌出不来"——而用户唯一能感知的是"我按了没反应"（与本次同时报的几条跳线病灶同形） | V40-①②③（假引擎跑真实数据路径，护栏一字未动照旧红/绿分明）；V41-③（LLM 不可达 ⇒ 载荷 `lyrics` 空 + `meta.vocal.reason='no_lyrics'` + `intent.lyrics ok=false why='unavailable'`，且出歌仍 202） |
| v5.11.4 | **词要有形状且过闸门**（机械校验，不信任提示词工程，与 `replica.closeToCatalog` 同一纪律）：必须含 `[Verse]`/`[Chorus]`（可含 `[Bridge]`/`[Intro]`/`[Outro]`/`[Hook]`）；剔掉「好的，」「以下是歌词：」「歌名：」这类话；正文（去掉段落标记后）≥4 行、≤80 行、≤4000 字；AI 产物同样过 `rules.moderateFields([lyrics, title])`，**命中即整段作废**（返回 null），不是把用户打成 `MODERATION_BLOCK` 400 | 没有段落标记的整坨文本会被引擎当歌词硬唱，用户一听就知道是机器糊的；机器写的词命中词库是模型的错，不该由用户承担 400 | V41-④（模型吐"以下是歌词：…"前缀与无段落标记的裸文本都必须被判不成词、留痕 `why='malformed'`）；V41-⑤（命中词库 ⇒ `why='moderation_block'` 且载荷 `lyrics` 空、出歌不被打挂） |
| v5.11.5 | **复刻侧给得出这个选择**：`POST /v1/replica/profiles/:id/feedback` 增可选 `body.lyrics`（≤4000、`\r\n` 归一、过审），原样落 `gen_params.lyrics` 并与用户点改同权（v2.19）；端侧谱卡**必须有歌词输入框**并写清「不填就由 AI 按这份风格画像自动写词（自己写可用 `[Verse]`/`[Chorus]` 分段）」，**用户填过的词不许被 AI 覆盖** | 复刻的产品定义是"词曲全新、只学风格"（v5.7.1），用户本来就没有词可填；界面既承诺了"可以不填"，就必须同时给"我偏要自己写"的位置 | V41-②（用户词优先：载荷 `lyrics` 逐字等于用户输入、假 LLM **零调用**、审计 `by='user'`）；`cd src/app && flutter test` 谱卡判词（歌词框在、提示语含 AI 与 `[Verse]`、提交带 `lyrics`） |
| v5.11.6 | **这条 AI 能力必须可被一条 SQL 追问**：审计事件 `intent.lyrics {user_id, intent_id, by:'user'\|'ai', ok, why?, chars?}` 逐次落痕（成功与失败都落，失败记 `why ∈ unavailable\|malformed\|moderation_block`）。揭晓页/播放器照旧只回显真出过词的歌词，AI 写的词与用户写的词在 `works.lyrics` 上不再区分，但**在审计上永远分得清** | 「AI 能力白做的么」这句话要能用数据回答，而不是靠人回忆；反过来，若哪天 AI 写词悄悄不生效了，运营看得到掉量而不是等用户投诉 | V41-①③④⑤ 逐条断言审计行的 `by/ok/why`；`S.db.all("SELECT obj FROM audit WHERE kind='intent.lyrics'")` |
| v5.11.7 | **AI 能力的等待时长不许拍脑袋**：`writeLyrics` 的超时取自 `config.llmTimeoutMs`（本机 8090 是思考模型，答案整体落在 `reasoning`，仓库 2026-11-23 就因推理耗时把单轮 LLM 从 20s 上调到 60s），并允许 `opts.timeoutMs` 覆盖；等死（AbortError / DOMException code=20）与连不上必须在审计里**分得开**，前者记 `aborted@<ms>ms` | 首版写死 30s：真机 K90（2026-11-30）一轮词实测 13~18s，还常与 replica 分析抢同一个 vLLM，一排队就破 30s ⇒ `why='unavailable' detail='20'`（DOMException 的数字码），界面那句「不填就由 AI 按这份画像自动写词」在真机上永远不生效，而假引擎秒回所以 V41 全绿 —— **假引擎测不出"等得太短"，这条只能由判词把数值钉住** | V41-⑦（`_test.defaultTimeoutMs() >= config.llmTimeoutMs`；假 LLM 慢 4s 仍须出词进载荷；`unavailableReason` 把 AbortError/code=20 写成 `aborted@60000ms`、把 `fetch failed` 原样留给"连不上"） |

## 构建产物归属与安装回读：共用路径上不许删别人的包（2026-11-30 追加，append-only）

> 由来：同一天下午两条真事故，都发生在 `build/app/outputs/flutter-apk/app-debug.apk` 这条**两条线共用**的路径上。
> ① 构建号没随 HEAD 推进：`scripts/agent_build.sh` 那轮 `versionName` 恒为 `d9a49d8-202611301416`、pubspec 恒 `0.1.0+1`，
>    同版本 `adb install -r` 被 MIUI 的 PackageManager **静默跳过**（`lastUpdateTime` 一直停在 14:18:55，adb 却照样回 `Success`）。
>    下一个 agent 为了破这个局 `adb uninstall` 了自己的包 + `pm clear` 掉数据 → 全新安装连对话框都不出，设备上从此没 app。
> ② 15:02 有人往共用路径放了颗 sha=`2174da99…` 的包，被我们脚本第 47 行按设计 `rm -f` **删了** —— 对方只能重建才能拿回来。
>    **这是我们这条线给别人造成的损失**，所以这一条只改我们自己的脚本，不许要求别人改。
> 纪律锚：一条线一个包名（A1）不动；身份只进 debug 变体、release 一字不动（A2 ③）不动；`versionName` 的形状
> `^[0-9a-fA-F]{7,40}-\d{12}$` 不动 —— 端侧 `lib/features/me/build_number.dart` 的 `hasGitIdentity` 认的就是它，改成秒级 14 位
> 会把屏幕上那一格判成"没有 git 身份"而变灰，而那个文件不在本条线的改动面里。**所以唯一性不靠秒，靠 ledger 预留。**

| 编号 | 契约 | 理由 | 验证 |
| --- | --- | --- | --- |
| B1 | **构建号必须每轮推进，且只能由入口抬**：debug 变体的 `versionCode` = **预留的 epoch 分钟 M**（Asia/Shanghai 显示），`versionName` = `<git 短哈希\|unknown>-<M 的 yyyyMMddHHmm>` —— 两者同源于同一个 M，恒等式 `versionCode*60 == epoch(versionName 的 12 位戳)` 必须成立。M 由 `scripts/mb_apk_identity.sh` 的 `mb_reserve_identity` 从 ledger（`build/app/outputs/flutter-apk/.mb-identity.ledger`）**预留**，规则是 `M = max(当前分钟, ledger 已用最大 M + 1)` ⇒ `versionCode` 严格递增（比"单调不减"更强）、`versionName` **每轮必不同**，同分钟连编、NTP 把墙钟往回拨、git HEAD 一字没动都顶得住。算法只此一处：gradle 只认环境变量 `MB_BUILD_ID`/`MB_VERSION_CODE`（校验形状与区间后用，不合式就忽略并 warn），**绝不在两处各算一遍** —— 两边各算必然出现"sidecar 说的号 ≠ 包体里的号"。三条硬规矩：① 取不到 git ⇒ `unknown-<时间戳>`，时间戳照给，绝不因 git 缺失让构建没身份或失败；② 不设 `MB_VERSION_CODE` 的裸 `flutter build apk --debug` **行为一字不变**（仍 `flutter.versionCode`），抬号只发生在本条线入口里 —— 擅自给所有人抬号会把同机上别人的包判成降级装不进去（A2 ② 的老规矩），这条新授权是它的**限定例外**；③ 上界 `MB_VERSION_CODE_MAX=2147483647`（Android 硬上限 2^31-1，那是公元 6053 年的分钟数；Play 的 21 亿上限与本变体无关），越界判不可上岗 | 今天中午就是 `d9a49d8-202611301416` + `versionCode=1` 两个恒定值让 `-r` 变成"看着成功其实没装"，而唯一的破局手段（卸载）会把设备身份一起毁掉 | `bash scripts/agent_build.sh --check` 打 ledger 审计表（M 严格递增、versionName 不重号、每条戳能解回自己的 M）+ 恒等式；`aapt dump badging` 的 versionName/versionCode 与 sidecar 逐字相等；同一分钟内连续 `mb_reserve_identity` 三次 ⇒ 三个不同的 M |
| B2 | **"adb 回 Success" 不再算装成功**：装之前必须读 `dumpsys package <pkg>` 的原文并打印（`versionName=`/`versionCode=`/`lastUpdateTime=`），装之后必须回读**双确认** —— `versionName` 与本轮逐字相等、`versionCode` 相等、`lastUpdateTime` 必须比装前**变大**，任一不过即判 FAIL 并 exit 非零。三种情形各自的处理：① **查不到**（dumpsys 里没有本包）⇒ 判不可装退出非零，要装全新机必须显式 `MB_ALLOW_FRESH_INSTALL=1` 且先跟设备的主人打招呼；② 设备上已经装着**本轮同一个 versionName** ⇒ 判"本轮无新东西可装"（这正是静默跳过的形状），不许原地重装；③ 设备上 `versionCode` 比本轮还大 ⇒ 判降级，先查是谁装的。装之前还要按 sidecar **复验一次 sha256** —— 今天下午真有过"校验通过 → 两次拷贝之间被另一条线重编 → 把我们骗去装了别人的包" —— **另见新条**：「版本=内容的函数（V1–V5）」的 V3 把本条升级成合取式 `装成功 = (设备上身份 == 本轮身份) ∧ (前台 user installed=true ∧ notLaunched=false)`；本条那三项全绿时前台用户仍可能根本没装上（成因是结构性的，见那条正文） | adb 的退出码与 `Success` 是**安装管道的输出**，不是**设备状态**；MIUI 的 PackageManager 会跳包而 adb 不知道。唯一可信的是设备侧清单回读，而它有两项：号要变、时间要新 | 四台假 adb（`get-state`/`shell dumpsys package`/`install` 全 mock，零设备动作）分别演：skip 型回 Success 但状态不动 ⇒ FAIL；同版本已在 ⇒ FAIL；空设备查不到 ⇒ FAIL 且要求显式放行；正常落包 ⇒ PASS（`lastUpdateTime` 变大）|
| B3 | **不许再靠 `adb uninstall` 破局**：脚本必须打印"如何安全重装"指引，顺序是——先用 `dumpsys` 证明到底装没装进去 → 首选**换身份重编再 `-r`** → 只有当设备上躺着 sidecar/sha 对不上的野包时才考虑先卸后装，且 **uninstall 会连带删掉该包全部本地数据**（`identity_device_key` 游客身份、服务器地址、登录态、草稿），`pm clear` 同样毁数据，**动手前必须告知设备的主人/老板并取得同意**；真要卸必须先留证（`dumpsys package > /tmp/pre-uninstall-<时间戳>.txt` + `pm path`）；被判降级时用 `adb install -r -d`（debug 包允许）而不是卸载重装 | 今天有 agent 用 `uninstall`+`pm clear` 破"同版本被跳过"，结果全新安装在这台 MIUI 上连对话框都不出，那台机上的 app 与设备身份一起没了 —— 破一个安装问题的代价不能是毁掉一台测试机 | `bash scripts/agent_build.sh --reinstall-guide` 有这一节；指引里必须出现"uninstall 会连带删本地数据""先告知""先取证"三条；指引用带引号 heredoc 打印（第一版不带引号，本机当场把 `pm clear`/`adb install -r -d` 当命令执行了一遍）|
| B4 | **共用路径上永不 `rm`**：`app-debug.apk` 是两条线共用的路径，"那儿有个 apk"本身不携带归属信息。归属判定必须五方一致才算"我们的"：① `aapt dump badging` 的 `package` == 本线固定包名；② `versionName` 合 B1 的形状；③ 旁边的 sidecar 在；④ `sidecar.sha256 == 实测 sha256`；⑤ ledger 里有这次构建的记录。任一条不过即按**陌生产物**处置。处置只有 `mv` 没有 `rm`：移进 `build/app/outputs/flutter-apk/quarantine/<yyyyMMddHHmmss>-<sha8>-<包名>-<tag>-<原文件名>`（sidecar 一并移入，同名不覆盖），并把"我移走了谁的什么"（sha256/mtime/package/versionName/判定依据）打进日志。同目录里的异物 apk 同样只移不删（`app-release*.apk`/`*.aab` 不归本脚本管，不动）。**构建非零退出也走这条路**：本轮留下的产物立刻移开，防僵尸产物冒充本轮。构建入口还必须先拿产物路径互斥锁（`mkdir` 原子 + `owner` 里的 pid，撞锁只让路不杀人；超时才当崩溃残留接管）| 15:02 那颗 sha=`2174da99…` 的包就是被我们按老脚本第 47 行 `rm -f` 删掉的，对方只能重建才能拿回来 —— 删别人产物是**不可逆的对外伤害**，而"移开留证"同样能达成"不让它冒充本轮产物"的目的；并发（两条线同时写同一路径）是这类事故的共同根因，所以 reserve 与构建都在锁内 | `grep -vE '^[[:space:]]*#' scripts/agent_build.sh scripts/mb_apk_identity.sh \| grep -nE '(^\|[;&\|[:space:]])rm([[:space:]]\|$)'` 无输出（可执行代码里零 `rm`）；往共用路径 `cp` 一颗别的包冒充（包名对而 sidecar 对不上）+ 一颗异物 ⇒ 跑构建后两者都出现在 quarantine 里、原位置为空、日志打印归属；`--check` 跑完两者原地不动（只读）|
| B5 | **产物必须能自证**：构建完成后把 `sha256 / versionName / versionCode / package / mtime / gitHead`（外加 `epochMinute / builtAt / builder / appIdSuffix / argv`）写进 sidecar `app-debug.apk.manifest.json` 并打屏；写完**立刻回读**一遍（写完就错比不写更坏）。下游装包前按 sidecar 核，**不许按文件名认人**：`bash scripts/mb_apk_identity.sh verify <apk> <期望包名> <ledger>`。sidecar 与 ledger 都是产物目录里的东西（`src/app/build/` 已在 .gitignore），不进仓 | 今天下午同一个 `app-debug.apk` 在两次拷贝之间被另一条线重编，文件名没变、内容换人，把我们对账的人骗去装了别人的包 —— "文件名对得上"从来不是证据，sha 才是 | `--check` 逐项比 sidecar 与 `aapt dump badging` 实况（package/versionName/versionCode）+ 实测 sha256 + 恒等式；任一项不符 exit 非零并打出两边原文 |
| B6 | **校验入口与构建入口同体且只读**：`--check`/`--dry-run` 只做校验，不构建、不移、不删、不装、不改 ledger，任何一条线都可以拿它自查；`--sweep` 只做归属处置；`--verify` 按 sidecar 三方核验（可选 `--install <adb目标>`）；`--reinstall-guide` 只打印 B3 的指引。`aapt` 找不到时判**硬失败**（可用 `MB_AAPT=` 指定，明知故犯才 `MB_ALLOW_NO_AAPT=1`，产物随之标 unattested 且下游应当拒装）—— 老脚本在找不到 aapt 时静默跳过包名校验（本机 `ANDROID_HOME` 为空、aapt 实际在 `~/android-sdk/build-tools/<版本>/aapt`，那三行候选一条都没命中过），等于把包名闸门装死 | 校验必须在装之前**便宜到人人肯跑**；而"读不出真值就当通过"的校验比没有校验更危险 —— 它给人一个绿色的假象 | `--check` 连跑两次的输出一致且对同一颗包 exit 0；把 `MB_AAPT` 指向不存在的路径 ⇒ 入口 exit 2 而不是放行；`--check` 跑前跑后共用路径的文件清单逐字节不变 |
| v5.11.8 | **承 v5.11.7：写词的等待时长下限 120s**（`max(config.llmTimeoutMs, 120000)`）| 2026-12-01 小米13（98fc9410）真机把对齐到 60s 的版本又打回一次：审计 `why='unavailable' detail='aborted@60000ms'`、载荷 `lyrics` 空而 `instrumental=false`。共享 vLLM 同一时刻还跑着 `replica_analyze`（它自己的天花板 90s，见 `prompts/replica.js:72` 那条"60s 贴脸"实测教训）—— **空闲 13~18s ≠ 排队 13~18s**，写一整首能唱的词，60s 属于贴脸 | V41-⑦ 第二条（`defaultTimeoutMs() >= 120000`，改小直接红）；真机复跑同账号同链：出歌 202 等待 35.6s、载荷 122 字含 `[Verse]/[Chorus]`、审计 `{by:'ai', ok:true, chars:122}` |

## 一条线一个工作区、一条线一颗权威产物（2026-12-01 追加，append-only）

> 由来：老板拍板要根治的那句话——「两条线共用同一个 checkout、共用同一份 `app-debug.apk`」。这一天为这件事出的四笔账，
> 全部是本机当天实测，不是推测：
> ① 15:02 别人放在共用产物路径上的产物（sha=`2174da99…`）被我方脚本按老版第 47 行 `rm -f` **删掉**，对方只能重建；
> ② 我方把一颗比 HEAD 旧 40 分钟的 `app-debug.apk` 装上了机（"装旧包"）；
> ③ 同一颗 `app-debug.apk` 在我方**两次拷贝之间**被另一条线重编 ⇒ 装到机上的是缺我方这轮代码的包
>    —— 这就是「智能体、复刻的能力为什么经常打包还会丢」的**真身**：能力没丢在代码里，丢在"抓错了文件"；
> ④ 又一例：构建前把外来产物扫进 `quarantine/`（处置是对的），但**它本来就不该和我们抢同一个文件名**。
> 承 B1–B6（上一条目）：B4 管住了"共用路径上不许删"，但"不许删"只做到不伤人，没做到**不互抢**。本条目补的是后半件事。
> 纪律锚：A1（一条线一个包名）一字不动；B4（永不 `rm`、陌生产物只 `mv` 进 quarantine）一字不动；
> B2（`adb` 回 `Success` 不算装成功）一字不动；`versionName` 形状（B1）不动 —— 端侧 `build_number.dart` 认的就是它。
> 本条目的改动面**只圈我们这条线**：`scripts/agent_build.sh`、`scripts/mb_apk_identity.sh`、
> `scripts/verify_capability_manifest.mjs`、`scripts/line_workspace.sh`（新增）与本文件。gradle/flutter 的落包路径
> 由 `src/app/android/build.gradle:8` 的 `rootProject.buildDir = "../build"` 硬编码，而 `src/app/**` 不在本条线改动面内 ——
> 所以**不接受"别人也别往那儿写"这种要求别人配合的条款**，只写我们单方面就能做到的。

| 编号 | 契约（**硬规矩，不是建议**：照做即可，做不到就是违约，不许"这次先这样"） | 理由 | 验证 |
| --- | --- | --- | --- |
| W1 | **一条线一个包名**：本条线永久 `com.musicbox.musicbox.agent`（= `applicationId` + 固定后缀 `.agent`）。`MB_APP_ID_SUFFIX` 只保留作**例外逃生口**（跟别人密钥签的包并排时才显式给，如 `.mi13`），**不许再造 `.agN` 变体**、不许"这一轮先换个后缀试试"、不许把缺省写进 gradle（A1 原样有效）。区分构建靠屏幕上看得见的 `versionName`（A3/B1），不靠包名 | 桌面上六颗一模一样的图标就是这么来的：用不可读的包名后缀去做可读性判断。包名一变，同机上的安装槽位、`dumpsys package` 回读、sidecar 里的 `package` 三方全部对不上，B2 的回读双确认直接失效 | `bash scripts/agent_build.sh` 首行打 `包名=com.musicbox.musicbox.agent`；`aapt dump badging` 的 `package=` 逐字相等；`scripts/capability_expected.json` 的 `lines` 里查得到该包名（缺条目即机检红） |
| W2 | **一条线一个权威产物目录**：本条线的产物永久躺在 `src/app/build/app/outputs/flutter-apk/<lineId>/`（本线 `lineId` 缺省 `agent`），配同目录 `app-debug.apk.manifest.json`（sidecar）与 `.mb-identity.ledger`（账本）。三条具体口径：① **只有唯一入口 `scripts/agent_build.sh` 能往权威目录里放东西**，放进去的动作是一次 `mv`（同目录 ⇒ 同文件系统 ⇒ rename 原子），且 **`mv` 之后必须复核 `sha256` + 大小 + 重新 `aapt dump badging`**，任一不符即整轮非零退出、产物 `mv` 进 quarantine；② gradle 默认的 `…/flutter-apk/app-debug.apk` 自本条目起降级为**一次性落地区（scratch）**——它只是 gradle 写字的地方，**永不作为"要装的那颗"、永不与别人争它**，上面出现的东西**一律视为别人的：只能 `mv` 进 `quarantine/` 留证，一条 `rm` 都不许有**（B4 继续管着权威目录）；③ 校验、自证、装包**只认权威那颗**：`--check` / `--verify` / `--install` 的缺省目标就是权威路径，拿 scratch 路径去核 = **判红**，日志必须把两条路径分开写清（scratch 与权威各写一行，谁都不许只写一个"产物="糊过去）。④ 账本换到 line-scoped 目录不等于换掉历史：首次运行必须从共用账本 `cp` 一份做正账（原文件一字不动），且预留 `versionCode` 时**两本账一起**取下限，否则换目录就是给自己发重复号，重演 B1 的"同版本 `-r` 被静默跳过" | "共用文件名"这件事本身就不携带归属信息：② 那两次事故里，判定当时都是绿的，因为抓的是别人刚重编的那一颗。sha 复核 + 只认 line-scoped 路径，使"抓错文件"从"靠人小心"变成机检项 —— 我们单方能做完，不需要别人配合 | `bash scripts/agent_build.sh`（不带 `--install`）⇒ 权威目录里出现 `app-debug.apk` 且 `…/flutter-apk/app-debug.apk` 不存在；`bash scripts/agent_build.sh --check` 只核权威那颗、并原样报出 scratch 现场而不动它；往 scratch `cp` 一颗假产物再跑构建 ⇒ 它出现在 `quarantine/`（**原地为空、文件还在盘上**，不是被删）；把 scratch 路径喂给 `--check` 或 `node scripts/verify_capability_manifest.mjs --apk <scratch>` ⇒ 判红并指出权威位置 |
| W3 | **装包只认 sidecar 六项**：`sha256 / versionName / versionCode / package / mtime / gitHead` ＋ `capability`，**任一项与现场实测对不上就不许装**，没有"看着像就装"这条路。具体：① `sha256` 必须等于包体实测（专治"文件名对得上、内容被换过"）；`versionName/versionCode/package` 必须等于 `aapt dump badging` 的实况；`mtime` 必须 ≥ 本轮构建开始；`gitHead` 非空；`capability` 必须是**对象**且与当下从构建输入算出的清单逐项相等（裸 `flutter build` 绕过入口的产物没有这一项 ⇒ 判 foreign）。② `adb install` 回 `Success` **不算装上**：装前装后都必须回读 `adb -s <目标> shell dumpsys package <pkg>` 的 `versionName=` 与 `lastUpdateTime=`（外加 `versionCode=`）—— `versionName` 与本轮**逐字相等**、`versionCode` 相等、`lastUpdateTime` 必须比装前**变大**，三者任一不过判 FAIL 退出非零（B2 原样有效，此处把它钉进"只认 sidecar"这一条里）。③ 装之前还要**再核一次** sha256 —— 今天下午那次就是死在"校验通过 → 两次拷贝之间被重编 → 装了别人的" | 六项是"这颗包 = 我刚编的那一颗 + 它带了我该带的东西"的最小完备证据链；缺 `capability` 只能证明"是我编的"，证不了"能力没丢"，而老板报的正是后者。`adb` 的 `Success` 是安装管道的输出，不是设备状态 | `bash scripts/agent_build.sh --check` 逐项打 sidecar 与 aapt 实况并比对；`node scripts/verify_capability_manifest.mjs --apk <权威> --sidecar <权威.manifest.json> --ledger <权威账本> --line <包名>` rc=0；改一个字节再 `--check` ⇒ sha 项红；删掉 sidecar 的 `capability` 再 `--check` ⇒ 判 foreign |
| W4 | **一条线一个工作区**：新线一律用 `bash scripts/line_workspace.sh ensure <lineId>` 开独立工作区（`git worktree add` 到 `../musicbox-<lineId>`，一条线一条 `line/<lineId>` 分支），此后**这条线只在该目录里构建**，不再进主 checkout 编。工具的四条不许：① 同名工作区/同名目录已存在 ⇒ **拒绝并说明**，绝不覆盖、绝不接管（`/home/jianzengliang/musicbox-models` 这类既有目录就是这种情形）；② **绝不 `rm`、绝不 `git worktree remove` 别人的、绝不 prune**（prune 会动别人的账），全程只新增；③ 只准备环境 —— 不构建、不装、不碰设备，`flutter pub get` / `flutter build` 只打印给人自己跑；④ 只 `cp` 新工作区里**缺失**的 `src/app/android/local.properties`（已存在一律不动），`etc/*.env`（含口令）**不复制**，`var/` 用 `MB_VAR_ROOT` 各线独立。可共享的缓存直接复用全局：`~/.pub-cache`、`~/.gradle`（gradle 自带文件锁，并发会排队不互踩）、`local.properties` 里的绝对 `flutter.sdk`/`sdk.dir`；`rootProject.buildDir` 是仓库内相对路径 ⇒ 每个工作区天然各有一份 `src/app/build`，这正是 worktree 在本仓可行的前提 | 第一层（W2）让"抓错文件"判红，但只要两条线还在同一个 checkout 里，就仍共用 `src/app/build`（gradle 中间产物、`.dart_tool`、`.flutter-plugins-dependencies`）与同一次 `pub get` 的结果 —— 增量构建被别人改动污染，正是 ② "装上一颗比 HEAD 旧 40 分钟的包"的温床。物理分开比约定小心可靠 | `bash scripts/line_workspace.sh ensure replica` ⇒ `git worktree list` 多出 `/home/jianzengliang/musicbox-replica`；同名再跑一次 ⇒ 幂等报告且不写任何东西；已存在的非工作区目录 ⇒ 拒绝、列出现场、rc=1；`grep -nE '(^\|[;&\|[:space:]])(rm\|pkill\|pgrep)([[:space:]]\|$)' scripts/line_workspace.sh` 无输出；`paths <lineId>` 输出的权威产物路径落在该工作区里 |
| W5 | **本条线脚本的处置纪律（跟着 B4 加码）**：① 杀进程只许按 pid 文件 + `kill -0` 确认存活，**永不 `pgrep -f` / `pkill -f`**；产物互斥锁 `mkdir` 原子 + `owner` 写 pid，**撞锁只让路、绝不杀持锁的进程**；权威目录与 scratch **各一把锁**，加锁顺序固定（先 scratch 后 line）。② 打印给别人的示例命令一律写在**带引号的 heredoc**（`<<'TAG'`）里，或者用 `printf` 逐字段拼 —— 不许把带 `$(…)`／反引号的值塞进不带引号的 heredoc：今天有 agent 因此真执行了一遍 `pm clear`。sidecar 的 JSON 由 `printf` 拼、值过 `mb_json` 转义，正是为此。③ 找不到 `aapt` ⇒ `exit 2` 硬失败（不装死、不"跳过校验"）。④ 本条线脚本里可执行代码**一条 `rm` 都不许有**，陌生产物只 `mv` 进 quarantine（含 scratch 与权威两处，`quarantine/` 里既有的每一件都不许删）。⑤ 不碰设备：构建默认**不带 `--install`**，设备验证归设备那条线 | 今天两起"覆盖别人在制品 / 误删别人产物"的共同根因是"按名字找进程、按文件名认人、按记忆下结论"；heredoc 那次则是把文档当命令执行 —— 三条都是"工具替人做了危险的决定" | `bash -n` 每个脚本；`node --check scripts/verify_capability_manifest.mjs`；`grep -rn "app-debug.apk" scripts/` 逐处过一遍：校验/安装/自证用途全部指权威路径，留在 scratch 用途的每一处注明为什么留；`grep -nE '(^\|[;&\|[:space:]])(rm\|pgrep\|pkill)([[:space:]]\|$)' scripts/agent_build.sh scripts/mb_apk_identity.sh scripts/line_workspace.sh` 无输出；带 `$(touch …)` 的 argv 喂给 `mb_write_sidecar` ⇒ 文件不被创建、JSON 仍合法 |

## v5.12 共享 vLLM 慢的时候，出口必须替用户挡（2026-12-02 追加，append-only）

> 由来：2026-12-01 小米13（98fc9410）真机验 AI 写词，审计落 `why='unavailable' detail='aborted@60000ms'`
> —— 60s 天花板又被共享 vLLM 的排队撞死一次（前一天 K90 是 30s→`detail='20'`）。顺着这条线量下去，
> 发现"慢"在这一家服务里被处理得很粗糙：14 个 LLM 调用点共用一条 `/chat/completions`，每个模块自己
> 拍一个超时（30/60/90/120 各一处），思考 token 谁都没关过，一次网络抖动就把画像永久打成降级，而
> 用户端侧 30s 就收到"网络连接失败"、按钮复活、再点一次 —— 两单两扣。
> 实测在案（`tmp/llm_thinking_probe.py`，同一 prompt 各跑 3 次）：词表映射 6.8s→2.7s、写整首词
> 16.5s→5.2s（关思考那一档），并发 4 路墙钟 13s ⇒ **瓶颈是单请求的思考 token 与排队，不是吞吐**。

| 条目 | 规矩 | 现场 / 代价 | 验证 |
| --- | --- | --- | --- |
| v5.12.1 | **封闭词表映射一律关思考**（出口按任务声明 `thinking:false` → 请求体 `chat_template_kwargs:{enable_thinking:false}`），创作类（写词/归纳/文案）保留思考 | 2026-12-02 实测（`tmp/llm_thinking_probe.py`，同一 prompt 各 3 次）：词表映射 中位 **6.8s→2.7s**（reasoning 471 字→0），写整首词 16.5s→5.2s。仓库早就知道只有这一个开关真能归零（`prompts/intent.js` chatToolCall 注释），但普通 `chatCompletion` 从来没带过 —— 连"挑三个情绪词"都在付思考的钱。关的那些**输出都被白名单卡着**（`enforce`/`closeToCatalog`/字段表），想多了也不多给分 | V42-①（默认不许带 `chat_template_kwargs`，关时必须带且 `max_tokens` 降档） |
| v5.12.2 | **理解类入口必须"两档兜底"**：思考档失败/超时/排队不上 → 无思考档再要一次；不许一次异常就永久降级 | `synthProfile` 旧代码在 `for(attempt<2)` 里 **catch 直接 return null** —— 一次抖动就跳过第二次重试，这张谱永久走规则兜底、界面留下一句"理解服务没走通"。2026-12-01 小米13 真机正是这样：job 从建到完 **90.015s**（等于它自己的 90s 天花板），把握 40% 的降级谱出厂。写词同理：思考档撞死在 60s 之后交白卷，用户拿到空词 + 一首没人唱的歌 | V42-③（思考档超时后无思考档兜出带 `[Verse]` 的词，且标 `fast`）、V42-④（第一次 500 之后仍有第二次） |
| v5.12.3 | **并发闸 + 排队上限：宁快失败，不慢降级**；每次调用落 `llm.call` 审计（kind/ms/queue_ms/thinking/max_tokens/ok/why/retried） | 一台共享 vLLM 上所有人抢一条 `/chat/completions`：并发 4 路墙钟 13s（吞吐不是瓶颈，排队才是）。旧行为是让每个人排到超时，最后领一个降级结果 —— 用户等到天荒地老还不知道是"挤"还是"炸"。现在排不上就带 `LLM_QUEUE_FULL` 快失败，上层立刻走兜底；审计把"生成耗时"与"排队时长"分开记，以后调超时看数，不再靠真机碰运气（这一族已付三次学费：20s→60s、30s→60s、60s→120s） | V42-②（闸设 1 路 + 排队 300ms，第二路必须 <1.5s 拿到 `LLM_QUEUE_FULL`，且用完 `gateState()` 归零 —— 漏一格迟早全线停摆）、V42-⑤（审计字段齐全，`thinking`/`ok` 分开记） |
| v5.12.4 | **超时不许各模块各拍一个数**：唯一出口 `prompts/intent.js` 统一管，档位运行中可读改（`config.llmMaxConcurrent`/`llmQueueWaitMs`/`llmCheapTimeoutMs`，均**调用时**读） | 这一族历史上每个新模块都自己拍一个超时（30s/60s/90s/120s 各一处），于是同一台机器上"AI 到底能等多久"没有单一真源，修一处漏三处 | V41-⑦（写词下限 120s）+ V42-②（闸参数量级判词）共同钉住；`grep -rn "chat/completions" src/server` 必须只剩出口一处 |
| v5.12.5 | **慢的时候不许多扣钱**：意图卡必须在等 LLM **之前**原子占位（`UPDATE … WHERE status='ready' OR 占位超时`）；**AI 写的词不进幂等键** | 写词同步长在 `POST /v1/intent/:id/generate` 里（最长 120s），而端侧 Dio `receiveTimeout` 是 30s（`api_client.dart:99`）→ 按钮 30 秒就复活，用户再点一次；消费标记旧代码落在 `dispatchMusic` **之后** ⇒ 两次都过状态检查 ⇒ 两次 writeLyrics + 两次派单，又因 AI 两次词不同 **幂等键不同** ⇒ 两单两扣，而屏上从头到尾没有一单 | V43-①（第一次卡在写词时第二次必须当场 400、只 1 单、写词只跑一次）、V43-②（同参数重复提交命中幂等：同一 `job_id` + `credits_charged:0`） |
| — | **本批未做，已排队**：写词仍同步长在派单请求里（端侧 30s vs 服务端 120s 的错配只是被 V43 堵住了重复扣费，没根治）；进度页没有"AI 正在写词"档；create 全链零 `CancelToken`（离开页面照跑照扣，jobId 不回端侧就找不回）；`server.requestTimeout=120000` 会把慢请求掐成端侧"离线"红条 | 根治方向：generate 先建 job（`pending_lyrics`）立即回 202 → 后台补词 → 转 `queued` 让执行器领；配合进度页 note 上屏（`executor/lanes/intent.js:276-294` 的真 note 端侧每 1.2s 已拉回却没用）与 `AgentThinkingTile` 的"已等 N 秒"范式 | 待立项（需要 jobs 状态机 + 契约护栏 v40「无词不许发引擎」的回归） |


## 版本=内容的函数（V1–V5，2026-12-02 追加，append-only）

> 由来：老板 2026-12-02 的原话 —— 「**K90 所有的包我都删除了，然后你统一好版本，推一个最新的包过去**」，
> 以及同一天的「什么傻逼版本，智能体都不带，你还是智能体任务线的」。顺着这两句去量现场，量到的不是"感觉乱"，
> 是四条可复现的事实（全部留有原文，见 `tmp/evidence/`）：
>
> 1. **同一个 commit 一天内被连出三个版本号**：`8098209` 的 `versionCode` 走 `29936423→29936547→29936679`，
>    `versionName` 跟着 `…-202612021427 / -202612021639` 变。根因：**号与串都从墙上时钟派生**（epoch 分钟 + `yyyyMMddHHmm`）
>    ⇒ 重跑一次构建就"新出一版"，哪怕代码一字未改。版本成了**构建的副产品**，不是**内容的函数**。
> 2. **"装了却跑不起来"而回读全绿**：K90（serial `43328e37`，M332BF，Android 17，adb 目标 `100.75.247.55:5555`）
>    2026-12-02 18:31 原样取证：
>    ```
>    am get-current-user → 0            dumpsys activity users | grep mCurrentUser → mCurrentUserId:0
>    pm list packages | grep musicbox  → .mi13 / .agent / .e2e / .rendertest / com.musicbox.musicbox（五颗全在）
>      User 0:  ceDataInode=-1 … installed=false … stopped=true notLaunched=true …   ← 前台就是这个 User 0
>      User 10: ceDataInode=0  … installed=true  … notLaunched=true …
>    pm path com.musicbox.musicbox.agent → **空**（前台用户没有这份代码路径）
>    ```
>    结构性成因（照原文钉死，不许改口）：`scripts/agent_build.sh` 的 **`device_grep()` 只喂
>    `versionName=|versionCode=|lastUpdateTime=`，`User 0:` / `User 10:` 从未进过 pattern、也从未进过任何变量**
>    ⇒ 三项全绿而前台用户 `installed=false` 时**必然回绿** —— **这是结构性的，不是运气**。
>    （实物里还有第二种坑：`Queries:` → `queryable via interaction:` 段也印 `User 0:` 但**不带** `installed=`，
>    所以"看得见这个 user"必须要求"认得出 `installed=` / `notLaunched=` 字段"，否则就是拿无关段落当设备状态。）
> 3. **一条线一颗包、五颗图标长一样**：`.mi13` 出现在 K90 上本身就是串线证据；老板从桌面"删掉"只是把**当前用户**的
>    那份卸了，包体还在盘上（`pm list` 全在），而我们既看不见也说不清谁是谁。
> 4. **dirty 构建与干净包长得一模一样**：那天收尾那次重装 `gitDirty=7`（脏的是另一条线的 `src/server/**`），
>    身份里没有任何痕迹 ⇒ 装上去了谁都不知道跑的到底是哪份代码。
>
> 纪律锚（与前文同源，不另立一套）：处置一律**留证据不销毁**（quarantine 只 `mv` 不 `rm`、零 `rm`）；
> **状态归人改**（脚本只打印可复制命令，绝不替人改设备状态）；撞锁只让路不杀人、永不 `pgrep -f`/`pkill -f`；
> 判词的存在以实物为前提（不许自证式判词）；"代码里对"永远不当"屏幕上对"。

| 条目 | 规矩 | 现场 / 代价 | 验证 |
| --- | --- | --- | --- |
| **V1** | **版本 = 内容的函数，不是构建的副产品。**`versionName = <git 短哈希>[-dirty]·<lineId>`（例 `8098209·agent`、脏则 `8098209-dirty·agent`）；`versionCode` 是**从台账派生的确定性整数** —— 该 `(commit, dirty, lineId)` 已在台账 ⇒ **复用它的号（不 mint）**，新的才取「所有账本历史最大值 + 1」，且必须**严格大于每一个历史号**（倒退＝MIUI 静默跳过，B1 的老坑）。**`versionName`/`versionCode` 里不许出现时间戳**；时间只进 sidecar / ledger 的审计字段（`builtAt` / `mintedAt` / 登记时间）。**输入未变 ⇒ 复用已有权威产物**：比对**构建输入指纹**（Dart 全量 + 资源 + 原生侧 + 编译期注入 + `capability` 那套清单的规范形，只看内容不看 mtime），逐字相等就**不重编、不 mint、不 mv**，日志明说「无需重编：输入未变，复用 <身份>」；确实要同身份再出一版只许 `--force-revision "<原因>"`（抬一号并把原因写进台账，事后可查是谁抬的）。算法唯一真源：`scripts/mb_apk_identity.sh` 的 `mb_identity_of` / `mb_derive_identity` / `mb_build_input_fingerprint`（`scripts/agent_build.sh` 与 gradle 都只是**认账**，gradle 里那条正则只是形状白名单，不是第二套算法） | 号从墙上时钟派生 → 一个 commit 三个号（上面事实 1）；"输入没变"这件事没有尺子 → 每次重跑都发新号。代价：同一份内容重跑不再得到新号是**特性不是 bug**，想换号必须显式留原因；legacy 那批 `<git>-<12 位分钟戳>` 继续按老规则验（换算法那一刻把自己的历史判成"陌生"再 mv 走，就是拿刀砍自己上一轮） | `bash scripts/mb_apk_identity.sh identity <repo> <dirty> <lineId> <ledger> <额外账本>` 跑两次输出必须逐字一样；`fingerprint` 同理，改一个 Dart 字节必须变；**同一 commit 连跑两次 `bash scripts/agent_build.sh`**：第二次必须打「无需重编：输入未变，复用 <身份>」且 `versionCode` 一字不变、台账行数不增；`bash scripts/agent_build.sh --check` 验 sidecar 的 `identitySource`(reuse/mint/forced) + `buildInputFingerprint` + 「versionCode == 台账为该身份登记的那个号」；`node scripts/verify_capability_manifest.mjs --self-test` 的 V1 档 |
| **V2** | **产物必须能自证，不靠 sidecar、不靠 adb**：身份要烤进 APK，屏上那格、日志、每个请求的 `X-Client-Build` 头三处念同一个身份；三处不一致就是有人换了包。**本轮只立规矩，机制未落地**（`lib/core/build_info.dart` 生成 + 三处出口排在下一步，归端侧改动面）。本轮做到的最小版是「屏上那格 == `dumpsys` 回读」两处一致（屏上 1:1 裁条读数与 adb 回读逐字比对，取证进 `tmp/evidence/`） | 今天只有 `dumpsys` 一种问法能问"这台跑的是哪一颗"，这正是所有"版本混乱"体感的来源。**明写未做，免得下一轮把"契约里有"读成"机器上有"**（假开关那条老规矩：屏幕敢说、端上就得真读） | 已做部分：`me_build_number_test.dart` 判词 + 真机 1:1 读数比对；未做部分：三处出口一致性（排在 V2 落地那一轮，届时补判词，不许提前亮绿） |
| **V3** | **"装成功" = 前台用户真跑得起来，不是 adb 回 `Success`**。定义成合取式：**`装成功 = (设备上身份 == 本轮身份) ∧ (前台 user installed=true ∧ notLaunched=false)`**。回读必须**五件套**：① `versionName` 逐字 ② `versionCode` ③ `lastUpdateTime` 变大 ④ `pm path`→`pull`→`sha256sum`/`cmp` **逐字** ⑤ **前台用户可用性**。判红条件：前台用户 `installed=false`，**或**整份 dumpsys 里没有带 `installed=`/`notLaunched=` 字段的 `User <前台>` 块 ⇒ 整轮非零退出，并**打出但绝不执行** `adb -s <目标> shell pm install-existing --user <前台> <包名>`（**状态归人改**，同"quarantine 只 mv 不 rm"）。"前台用户"两路都读、都打进日志（`am get-current-user` 为主判据、`dumpsys activity users | grep mCurrentUser` 为旁证），**两路不一致就判红**，不许自动挑一路、不许只留一个数。解析**必须同时吃两种形状**（单行式与块状式；现场 K90=Android 17 是单行式，Android 13 那批是块状，只吃一种必在另一台假绿）。`pm path` 回空**不是**"没装"的证据而是 per-user 的形状之一（此时退用 `dumpsys` 的 `codePath` 取证，并照样判红） | 上面事实 2：三项全绿而前台 `installed=false` **必然**回绿 —— 因为 `User 0:`/`User 10:` 从未进过 pattern、也从未进过任何变量（**结构性，不是运气**）。代价：`notLaunched=true` 的包（装了从没在这个用户起过）不算装成功，必须由我们自己起一次 Activity 再回读，起不起来都照实写 | 解析与判词**只有一份**：`scripts/mb_apk_identity.sh` 的 `mb_peruser_parse` / `mb_peruser_judge`（`agent_build.sh --install` 调它，`node scripts/verify_capability_manifest.mjs --self-test` 的 per-user 两档也经 `bash … peruser[-judge] -` 调同一份）。红字必须打出 `pm install-existing --user <前台> <包名>` 且明写"只打印、绝不执行"；把实物变形成 `installed=false` / 块状式 / 整块删除三种，判词三种都必须红（`--self-test` 里就是这么咬的） |
| **V3 实物禁令**（与 V1/V2 同级） | **判词的存在以实物为前提**：`tmp/evidence/<机>-<身份>/dumpsys-peruser.txt` 不存在 ⇒ 那条判词**不许存在**，`--self-test` 里那两档也**不许存在**。实物必须**原样重定向落盘**（`adb -s <目标> shell dumpsys package <pkg> > …`），文件头记下取证命令原文、adb 目标、包名、两路前台用户回读与时间戳；**自测喂的是这份实物，不是照着记忆敲的字面串**（块状式那一支也必须由实物的同一批字节**变形派生**，不许手敲字面串）。实物缺位时 `--self-test` 与汇报里必须明打明写**「per-user 判档：未做（缺 dumpsys-peruser.txt 实物）」** —— `--self-test` 的 `rc=0` 只证明**已有档没退化**，**不证明新档存在**，更不许静默绿让下一轮读成"过了"。取证**先于动作**：装之前、`pm install-existing` 之前各先落一份现场；处置类动作**执行前后各回读一次留两帧** | 这条是防"自证式判词"的：判词先写、实物后补（或干脆不补），机检就变成自己给自己发合格证 —— 今天那三项全绿的回读就是这么骗过我们的 | `node scripts/verify_capability_manifest.mjs --self-test`：实物在 ⇒ 跑 per-user 两档并打印实物路径/前台用户/解析形状；实物不在 ⇒ 必须出现「未做（缺 dumpsys-peruser.txt 实物）」字样。`agent_build.sh --install` 在取证没落盘时**直接拒绝安装**（"没有实物就不许装"） |
| **V4** | **dirty 就是脏，脏包不许上老板点名的机器**：`gitDirty≠0` ⇒ 身份里带 `-dirty`，且**默认拒绝 `--install`**；要装必须显式 `MB_ALLOW_DIRTY=1` **并在交活汇报里申报**（谁批的、脏在哪几个文件）。两条判据任一命中就拒：① 本轮工作区未提交改动 ≠0（含未跟踪）；② 要装的这颗身份里带 `-dirty`。读不到 git 状态按**脏**处理（保守侧，宁可拒装也不放脏包上机） | 上面事实 4：那次 `gitDirty=7` 是另一条线的在制品把树弄脏的 —— 脏包与干净包在屏幕上长得一模一样，装上去谁都不知道跑的是哪份代码。代价：本轮自己的脚本改动也是脏 ⇒ 那一轮就是脏包，必须申报（屏幕上照实念 `-dirty`，**不许把它抹掉**） | `bash scripts/mb_apk_identity.sh install-allowed "<带 -dirty 的身份>" 3` ⇒ 非零且红字含 `MB_ALLOW_DIRTY`；同一命令带 `MB_ALLOW_DIRTY=1` ⇒ 零且打 `【申报】`；干净身份 ⇒ 零（不误拦）。`--self-test` 的 V4 档跑的就是这三条 |
| **V5** | **一台机器一条线；包名只用于分线，不用于分版本**：本条线永久 `com.musicbox.musicbox.agent`（W1 原样有效），**区分版本靠屏幕上看得见的 `versionName`，不靠包名**。别人/别的线的遗留包（`.mi13` / `.e2e` / `.rendertest` / 正式名那颗）是**别人的登录态与草稿** ⇒ 清理不可逆，**必须老板点名才 uninstall**；本条线的脚本与 agent **一颗都不许 uninstall、不许 `pm clear`**，也不许为了"对比"去点开别人的 app（机主在用这些机器）。要一张 `scripts/mb_versions.sh devices` 把"哪台机器上有哪些 musicbox 包、各自哪次提交、什么时候装的"一屏列出来（**该脚本本轮未写，排队中**） | 上面事实 3：桌面上五颗图标一样、`.mi13` 出现在 K90 = 串线证据；老板以为删干净了，实际五颗全在、只是当前用户那份卸了。谁都能 `uninstall` 一次的后果是别人的登录态与草稿一起没了（B4 的老账） | 人工审 + `pm list packages`/`dumpsys` 取证进 `tmp/evidence/`；脚本侧硬约束：`scripts/agent_build.sh` 与 `scripts/mb_apk_identity.sh` 里 `grep -nE '(^\|[;&\|[:space:]])(rm\|pgrep\|pkill)([[:space:]]\|$)'` 无输出，且没有任何 `uninstall` / `pm clear` 调用点 |
| — | **本批未做（明写，免得下一轮把"契约里有"读成"机器上有"）**：① V2 的三处自证出口（`build_info.dart` / `X-Client-Build` / 服务端 audit 记一行）还没落地；② `scripts/mb_versions.sh`（devices / artifact / history / where）未写；③ `--self-test` 的块状式那一支是**由 K90 单行式实物变形派生**的回归，Android 13 那批机器的**现场实测**本轮没做（按本轮禁令没碰 K40），拿到那份实物之前不许说"块状式实测过"；④ K90 上那 4 颗遗留包一颗未动，等老板点名 | 这些都不是"顺手补一下"就能亮绿的东西：V2 要动端侧三处出口、`mb_versions.sh` 要读五颗包的真实回读 —— 拿"代码里写了"当"机器上有"正是本条要根治的病 | 每条都在"排队"里挂着；落地那一轮必须带自己的实物（屏上 1:1 读数 / `dumpsys` 原文 / 新判词的红色跑法），不带实物不许写"已完成" |

## 底部第 4 格恒为「智能体」（2026-12-02 老板拍板，append-only；只加不改）

| 条目 | 契约 |
| --- | --- |
| **拍板原文** | 老板 2026-12-02 原话：**「任何情况必须显示为智能体，固定的。别再扯什么离线」**。前置的那句是 **「什么傻逼版本，智能体都不带，你还是智能体任务线的」** —— 两句合起来是本条的全部依据，不复述、不引申。 |
| **本条取代（只取代"显示"这一件事）** | 取代 `D-3 / v5.5.15 / v5.9.6` 里「底部第 4 槽位数据驱动：伴创灰度命中才顶替『人格』，未命中回『人格』」的**显示口径**：第 4 格**恒为智能体**，远端灰度位、离线、`remoteConfig` 没落地一律不构成把它换回「人格」的理由。那几条正文一字未动（append-only 纪律），以本节为准。 |
| **为什么必须钉死** | `cocreateEnabledOf(rc)` 的既有语义是「配置没下来按**关**处理」—— 于是服务器起不来 / 手机连不上服务器时，第 4 格静默变回「人格」，智能体入口在屏幕上整体消失。**包里带着**（capability 自证块 `agentTier.assembled/wired` 为真、工具与技能都挂着）**而屏幕上看不见**，在用户那儿就等于"没做"。这一格上"屏上有没有" > "代码里有没有"。 |
| **实现口径** | 唯一铰链 = `lib/features/creation/tier_config.dart` 的具名常量 `kAgentSlotAlwaysVisible`（写死 `true`）。`root_shell.dart` 的两处（`IndexedStack` 第 4 项、`_BottomNav` 第 4 个 destination）与 `agent_cocreate_page.dart` 的 `open` 都必须过它，不许各自散着写 `true`。 |
| **边界（不许扩大解释）** | 只钉"底部第 4 格与它那一页的显示"。`cocreateEnabledOf` 继续管它原本管的东西 —— 创建页档位列表可见性、`CreationTiers.resolveStoredTier` 的落库兜底、小助理的 `cocreateEnabled` 入参等，**该灰度照旧灰度**。撤销本条必须走契约（改本节），不许直接改代码。 |
| **人格页不许成孤儿** | 「我的 → 声音与人格」那条进 `PersonaPage` 的入口必须无条件在（`me_page.dart`）。这是 `D-8`「换人与入口同批上线」的延续，机检继续咬。 |
| **机检** | `scripts/verify_agent_ui.mjs` 反向咬三处：① 第 4 槽位的条件若回到 `cocreateEnabledOf(rc)` ⇒ 红；② 拍板常量被抹掉 ⇒ 红；③ `showAssistantDockAt` 不再排除第 4 格 ⇒ 红。三个反例 2026-12-02 都真跑过（改完立刻 `cp` 回原文件，`diff -q` 确认一字未变）。 |
| **用例** | `test/agent_ui_test.dart`「createAgentMode 关闭…但第 4 格那一页仍必须渲染智能体本体」：`还没对你开放` 必须 `findsNothing`、`AgentComposer` 必须 `findsOneWidget`。`test/agent_entry_routing_test.dart`：第 4 格 `showAssistantDockAt` 恒 `isFalse`（这两条在拍板前判的是相反方向，**改的是期望不是删除断言** —— 谁改回去就红）。 |
| **本批未做（明写）** | ① 服务端灰度位与 `/v1/config` 一行未动（`src/server/**` 不归本条线）；② K90 是**人工验收机**，本轮只在 K40 上自测，K90 的装包/屏证由人工验收时完成；③ `AgentCocreatePage` 的 `!open` 分支与 `_closedHint` 故意留在代码里不删（拍板的反面证据，也是撤销时的落点）。 |

## V1 补：脏构建的身份并上构建输入指纹（2026-12-02 二稿，lead 拍板「取更硬的那一种」，append-only）

| 条目 | 契约 |
| --- | --- |
| **补的是哪条** | 只补上面「版本=内容的函数（V1–V5）」里 **V1 的脏树一侧**，其余一字不动。V1 说"身份 = 内容的函数"，而 `(commit, dirty, lineId)` 这个函数在**脏树下对"内容变了"不敏感** —— 同一个 commit 反复改工作区，身份与号都纹丝不动。本条把这条腿补硬。 |
| **形状** | `versionName = <git7>-dirty+<构建输入指纹前 6 位>·<lineId>`，例 `3c47133-dirty+c57515·agent`。**干净构建不并**（内容就是那个 commit，并了会因构建机差异长出多个身份）。`+<6 hex>` 只许跟在 `-dirty` 之后，出现 `8098209+444903·agent` 一律判违约。6 位只为屏幕上念得完；**全 64 位仍逐字进 sidecar 与台账的 `buildInputFingerprint` 并被机检逐字比**。 |
| **号的派生跟着走** | `versionCode` 仍是台账的函数，但键里多了指纹 ⇒ 同一 `(commit, dirty, 指纹, lineId)` **复用**台账里的号（复用腿一条不松：同内容重跑仍打「无需重编：输入未变，复用 <身份>」，台账不多一行）；内容变了 ⇒ 身份变 ⇒ 号自然 `历史最大 + 1`。**"内容变了号必须变"不靠人手工抬**。 |
| **没有指纹就不许发身份** | `dirty=1` 且没给构建输入指纹 ⇒ `mb_identity_of` 当场判红（"脏构建必须把构建输入指纹并进身份"），**绝不悄悄降级成旧的无指纹形状**。宁可停下也不发一颗屏上分不出的身份。 |
| **认旧物（不许砍自己历史）** | 无 `+fp6` 的 `8098209-dirty·agent` 与 legacy 的 `<git>-<12 位分钟戳>` **继续被认账**（台账 49 行与机器上已装的包都靠它），但**派生新身份一律走带指纹的新形状**。认账 ≠ 放行手写：`8098209-202612021639·agent`（把时钟塞进身份）、`+4449034`（位数不对）、`+` 不在 `-dirty` 之后，一律拒。 |
| **台账 sha 必须与包体逐字相等** | 加两条机检：① 台账某身份的 `buildInputFingerprint` 前 6 位 ≠ 身份里那个 `+fp6` ⇒ 红（身份串里的指纹不是这台机算的那份）；② **同一身份登记两份不同 sha256 ⇒ 判红**（今天这条就抓得住：`8098209-dirty·agent`/29936680 底下先封 `a94b70ab` 后换 `504ade4b`，「我的」那一格两版**完全同名**，人工验收机拿到哪一颗没人知道 —— 老板"版本混乱"的体感就是这么来的）。 |
| **`--force-revision` 退回原位** | 有了本条，"内容变了而身份没变"这个场合**不该再出现** ⇒ `--force-revision` 只留给极少数人工场合（同一份内容确实要再出一版）。它**不许用来遮丑**；用了就必须在台账留下**原因原文**，`--reinstall-guide` / 台账打印里逐字可见（新增输出行：`└ 强抬原因（原文）：…` 与 `└ 该轮构建输入指纹：…`）。 |
| **验收段（机检怎么算过）** | `node scripts/verify_capability_manifest.mjs --self-test` 的 V1 补档，全部**调唯一真源 `scripts/mb_apk_identity.sh` 当场跑**，不在机检里另算一遍：① 同内容两次派生逐字一样；② **指纹 aaaa… 与 bbbb… 必须派生出不同身份**（内容变了身份就变）；③ 同指纹两次派生必须一样（复用腿没坏）；④ 不给指纹必须 rc≠0 且红字点名"V1 补"；⑤ 干净构建给了指纹也**不许**并进去；⑥ 7 位指纹被拒。 |
| **per-user 自检的验收段（2026-12-02 被真实物咬出来的一条，lead 拍板写死）** | V3 的 `--self-test` 分两类跑，**两类期望相反，混一类就是假红**（今天真混错过：拿装成功的实物 `installed=true` 做"单行→块状"形状互换，判词本该绿，却被要求判红 ⇒ 自测红，而解析器是对的）：<br>· **红字回归** —— 把 `installed` 掰成 false、把整个 `User <前台>` 块删掉 ⇒ **必须红**，且必须打出那条**只打印、绝不执行**的 `pm install-existing --user <前台> <包名>`（至少 2 种）。<br>· **形状回归** —— 同一批字段在**单行式 ↔ 块状式**之间换排版 ⇒ **必须仍然绿**、解析出的 `shape` 必须变成另一种、`installed/notLaunched` 必须与原件**一字不变**、**判词不许翻向**（原件绿/红，换排版后还得同向 —— 判词依赖排版就是假绿的入口）（至少 1 种）。<br>· 两类都不许在缺 `dumpsys-peruser.txt` 实物时存在：缺实物只许明写「per-user 判档：未做（缺 dumpsys-peruser.txt 实物）」，并声明 rc=0 **不等于**那条查过了。 |

## 装包入口必须真装（2026-12-02 三稿，lead 拍板，append-only）

> 今天最疼的两个 bug 里第一个属于这类：**活儿没干，却回绿**。`--install <目标>` 在全新构建那条路上
> 根本不装，只打印一份"怎么装"的处置指南就 `rc=0`；而 `--help` 第 64 行白纸黑字写着"构建后装到该设备"。
> 看日志的人（就是我）以为 K90 装上了，去设备上查，躺着的是 **15 分钟前那颗脏包**。
> 静默不装比报错危险：报错有人会修，假绿会让人**拿旧包做人工验收**。

| 条款 | 内容 |
| --- | --- |
| 三条路径，一条都不能少 | `scripts/agent_build.sh` 的装包有三条路：**复用腿**（构建输入指纹逐字相等 ⇒ 不重编、复用权威产物）、**verify 腿**（只校验后装）、**build 腿**（真构建完再装）。三条**都必须真装**，且都走**同一份**"装完回读"（`verify_install`）：`versionName` / `versionCode` / `lastUpdateTime` 三件 + `pm path`→`pull`→`sha256`/`cmp` 逐字相等一件 + 前台用户 `installed=true ∧ notLaunched=false`（V3）一件。**五条全绿才叫装成功**。 |
| 指南是兜底，不是交差 | 「`adb install -r` 回了 Success 但设备上没变」那份处置指南只在**没有 `--install`** 的分支里出现。任何一条路径在给了 `--install` 之后**只打印指南就 `rc=0`** ⇒ **违约**，构建入口不许入仓。今天那个 bug 就登记在这里当反例：`--help` 承诺了装 → 日志打指南 → `rc=0` → 设备上是 15 分钟前的旧包。 |
| adb 的 Success 不算数 | 装包成功与否**只以设备侧回读为准**。`adb install` 回 `Success` 而装后 `versionName`/`versionCode` 不是本轮那颗、或 `lastUpdateTime` 纹丝不动 ⇒ 一律判红（PackageManager 会把同版本 `-r` 静默跳过却照样回 Success）。 |
| 装前必须再核一次字节 | 构建腿在装之前必须再跑一次 `run_check`（防"校验通过 → 两次拷贝之间产物被重编"），核对不过宁可不装。 |
| 验收段（机检怎么算过） | `node scripts/verify_build_entry.mjs --self-test`（判据不许在机检里另算一份，只查入口有没有真走到 `verify_install`）：<br>· **静态**：三个锚点（复用 / verify / build）各自必须**认领**至少一处 `verify_install` 调用点；`if [ -n "$INSTALL_TARGET" ]; then` 的 then 分支里没有 `verify_install` ⇒ 红；在 then 分支里直接打 `reinstall_guide` ⇒ 红。<br>· **行为（假 adb）**：`MB_ADB=scripts/mb_stub_adb.sh` 把入口整条跑一遍（一个字节都不写进真机），必须 ① stub 收到过 `install -r`，② 入口打出「装成功（合取式全绿）」，③ 反向 fixture（stub 回 `Success` 却不变身份）必须 `rc≠0` 且红字落在五件套上。<br>· **变异自证（装反时必须红）**：把 build 腿的 `verify_install` 摘掉 ⇒ 静态判据必须红（实测报 3 条）；这一档不存在，静态判据就只是一段装饰。 |
| 只读边界 | 这一条机检跑在**假 adb** 上，取证目录由 `MB_EVIDENCE_ROOT` 指到调用方给的临时目录；真机（K40/K90）在这条机检里**一次都不被访问**。 |

## V4 的判据钉在要装的那颗包上，不钉在工作区（2026-12-02 三稿，lead 拍板，append-only）

> 第二个"看起来成功了"：包是**干净树**编出来的（身份 `4f350d2·agent`，屏幕上不带 `-dirty`），我随后只改了
> `scripts/agent_build.sh` 一个**脚本**文件 ⇒ 工作区脏 1 个 ⇒ V4 把这颗与 HEAD 逐字相同的干净包拦在机外。
> 而人为了装机去用 `MB_ALLOW_DIRTY=1`，日志里就留下一条**说谎的【申报】**——屏幕上不带 `-dirty`，日志却说"装的是脏包"。
> 判据问错了问题：它问"工作区脏不脏"，该问的是"**要装的这颗包脏不脏**"。

| 条款 | 内容 |
| --- | --- |
| 豁免三条机器查，全等才放行 | 唯一真源 `scripts/mb_apk_identity.sh` 的 `mb_v4_artifact_is_clean <apk> <期望的干净身份> <本轮构建输入指纹>`（CLI 自查：`bash scripts/mb_apk_identity.sh v4-exempt …`）：① 要装的这颗的身份**不带 `-dirty`** 且逐字等于"当前 HEAD 该有的干净身份" `<gitShort>·<lineId>` —— **HEAD 一动即作废**；② 它的 `sidecar.buildInputFingerprint` 与本轮现算**逐字相等** ⇒ 工作区脏掉的那些文件一个都没进这颗包；③ 任一不成立（改了 `src/app/{lib,assets,android}` / `pubspec.*` / `analysis_options` / dart-defines / 能力清单）⇒ **不豁免**，照旧走脏包闸门。**`sidecar` 里读不到 `buildInputFingerprint` 一律算不相等**（读不到当相等 = 假绿）。 |
| 这不是逃生口 | `MB_ALLOW_DIRTY=1` 原样保留，语义不变："我知道装的是脏包，我就是要装"，照旧打【申报】。豁免与它**是两条路**：豁免生效时**不打**【申报】，也不许要求申报。 |
| **【申报】不许说谎** | 屏上身份（`versionName`）**不带 `-dirty`** 时，日志里**不许**出现"装的是脏包"或【申报】。申报只能描述**这颗包**的真实状态，不能描述工作区的天气。 |
| 判据只此一份 | 两个装包入口（build / verify）共用同一份谓词；node 机检也调它，**不许在机检里另抄一份判据**（今天一个身份形状抄三份就漏过一回，判据抄两份同理）。 |
| 验收段（机检怎么算过） | `node scripts/verify_capability_manifest.mjs --self-test` 的「自检（V4 补）」档，五个 fixture 全部**当场跑唯一真源**：干净身份 + 指纹相等 ⇒ 豁免且打「V4 豁免」；身份带 `-dirty` / 指纹不等 / HEAD 变了 / sidecar 没有 `buildInputFingerprint` / 身份缺 `·lineId` ⇒ **五种都必须 rc≠0 且红字点名原因**；豁免输出里出现【申报】⇒ 红。<br>`node scripts/verify_build_entry.mjs --self-test` 再补两记变异：把入口里的豁免钉死 ⇒ 与 HEAD 逐字相同的干净包必须被 `✗ V4 拒装`（实测 `rc=2`）；同一变异体 + `MB_ALLOW_DIRTY=1` ⇒ 日志**必须**冒出【申报】而屏上身份不带 `-dirty`（这条证明"说谎的申报"**能被机检看见**，不是靠人肉盯）。 |
| 实测（今天，2026-12-02） | 装对时绿：`4f350d2·agent` 那颗在"脏的是脚本"的工作区里被豁免放行、日志打「V4 说明…没有一个进这颗包」、无【申报】。装反时红：给 `src/app/lib/features/creation/tier_config.dart` 追加一行注释 ⇒ 指纹从 `57831fbb…` 变 `eb8532f8…` ⇒ 豁免不触发 ⇒ `✗ V4 拒装` `rc=2`（改完已复原，`git status --porcelain src/app/lib` 为空）。 |

## 判连通只能站在设备上打（2026-12-03 补，lead 拍板：装包前加只读探测；append-only）

> 第三个"看起来成功了"：老板在验收机上看到红横幅「连不上服务器 http://100.81.83.59:7900」，而我拿的证据是
> **开发机上** `curl 100.81.83.59:7900/healthz` 返回 200。本机通 ≠ 设备通（设备走自己的网卡/DNS/VPN，服务端也可能只绑了回环）。
> 更糟的是"连不通"与"装包失败"被混成一件事：要么装完包才发现连不通，要么把服务端的问题写成包的问题。

| 条款 | 内容 |
| --- | --- |
| 探测必须从设备上发 | 装包入口在 `--install` **之前**做一次**只读**探测：先从设备上取它真正要连的基址（`run-as <包> cat shared_prefs/FlutterSharedPreferences.xml` 里的 `flutter.cfg_base_url`；没有 ⇒ 回退打包默认 `config.dart` 的 `MUSICBOX_BASE_URL` `defaultValue`，并**写明来源**），再 **`adb -s <目标> shell curl …`（其次 `nc`）真打一次**。实现里**不许出现任何一条不挂在 `adb -s <目标> shell` 上的 curl** —— 本机 curl 冒充设备侧 = 违约。基址是 origin 时补 `/healthz`（服务端根路径没路由，直接打 origin 会拿 404，今天中招一次）。 |
| 不通只打红字，不阻断装包 | 装包与连通是**两件事**：探测不可达 ⇒ 装包照做（`rc` 仍为 0），红字必须逐字给三样 —— **① 探测到的基址（含来源）② 设备侧的失败原文（`000`/`Connection refused`/`timeout`/DNS）③「这不是装包失败，是这台连不上服务端」**。反过来也不许：把服务端的问题写成"装包失败"，就是把两个病混成一个。 |
| 没测 ≠ 通 | 设备上既没有 `curl` 也没有 `nc` ⇒ 必须明写「**没测**」并给原因，**不许**拿本机 curl 顶这一格，也不许留空。`mb_versions.sh devices` 的「基址可达性」列同理：**不许留空、不许写「未知/待定」**，只能落在「通 / 服务端不可达（设备侧实测）/ 未测（原因）」三档之一。 |
| 判据只此一份 | `mb_device_base_url` / `mb_device_http_probe` 只有一个实现（`scripts/mb_apk_identity.sh`，CLI 自查：`bash scripts/mb_apk_identity.sh probe <adb目标> [包名]`），装包入口、`mb_versions.sh devices`、node 机检都调它，**不许各抄一份**。 |
| 验收段（机检怎么算过） | `node scripts/verify_build_entry.mjs --self-test` 的判据 D：① 静态扫探测实现，任何带 flag 的 `curl` 调用没挂在 `adb … shell` 上 ⇒ 红；② 假 adb（`MB_ADB=scripts/mb_stub_adb.sh`）跑正向 ⇒ stub 调用日志里必须看得见 `curl -sS`，且入口打出「设备侧实测 http_code=2xx」；③ `STUB_PROBE=fail` ⇒ **rc 必须仍为 0**（装包没被网络绑死）且红字三样齐、五件套回读仍走完；④ `STUB_NOTOOLS=1` ⇒ 必须写「没测」且不许冒 200；⑤ `STUB_PREFS=<非默认端口>` ⇒ 探测必须跟着设备上存过的那颗打，不许拿打包默认糊。**变异 3 自证**：把入口里那段探测整段摘掉 ⇒ 红字三样必须全部消失（消失不了说明那三样是别处顺手打的，D 抓不住"探测没做"）。`scripts/mb_versions.sh --self-test` 档5 再把三档判词钉死（留空 / 写「未知」即红）。 |
