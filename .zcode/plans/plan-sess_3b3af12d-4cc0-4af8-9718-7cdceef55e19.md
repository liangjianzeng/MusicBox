# 「复刻」档 + 「翻唱」入口 · 推荐方案（契约 v5.7 草案，等你拍板）

## 一、产品定义（按你的口径收敛）

| | **复刻**（新档 tier=4） | **翻唱**（曲库动作，非档位） |
|---|---|---|
| 词与曲 | **全新**（AI 写/用户填） | **不变**（就是原曲音频） |
| 变的是 | 风格画像：曲风/情绪/BPM/配器质感/**声线风格** | 音色/声线（选人格变声）+ 升降调 |
| 来源 | 曲库作品 / 本地上传 / 联网搜索（歌名→文字资料） | **仅自己的曲库作品**（词曲归你或 AI 生成，版权干净；他人歌曲只能走复刻） |
| 声线维度 | catalog voice 词（女声/气声/沙哑…）+ 可挂**自己的**人格 | 既有 persona 变声链（v5.6 clone_strength 全链） |

**合规边界（写进契约，不可谈判项）**：不做歌手声纹提取（v5.2.5 红线）；分析只到风格特征层，不抄旋律不抄词；上传音频 72h 自动删；产出声线只能落词表。

## 二、复刻数据流（全部挂靠现有设施，不新造轮子）

```
来源三通道 → 分析 job（executor：ASR 听词+情绪/事件）→ 服务端 LLM 归纳
  → 复刻谱 replica_profile（catalog 四域词表封闭 + BPM估 + 摘要 + 来源/置信度）
  → 你的自由反馈 → 意图卡（复用 intent 全链：ask_budget=3 选择题收敛、点改、确认）
  → 拍板 → 既有 generate 派单（计费/幂等/账本/审核零改动）
  → 产物 lineage='replica' + 「复刻自《X》风格」标注 + 谱沉淀「我的→复刻偏好」可复用可删
```

**你拍板的 8 个决策点（均为推荐项，可逐条改）**：
1. 【推荐】分析放 executor 新 job `replica_analyze`（拉单架构不破坏；服务端只做 LLM 归纳）
2. 【推荐】收敛交互复用意图卡链（不新造确认 UI，IntentFlowPanel 现成）
3. 【推荐】复刻谱存新表 `replica_profiles`（迁移 v22；不用 agent_memory——它无 scope、300 字上限、语义是偏好不是画像）
4. 【推荐】一期**不上 DSP 频谱分析**：BPM 由 LLM 按曲风估、复刻谱上标「估」可改；二期 librosa（worker venv 已有依赖）
5. 【推荐】声线=词表+自己人格；他人歌曲不给声纹，给风格
6. 【推荐】翻唱一期=既有 `POST /v1/works/:id/cover`（works.js:366，ownWork 校验已有）+ 详情页入口；换男女声升降调走既有 DSP pitch 作可选参数
7. 【推荐】联网通道只搜**文字资料**（复用 websearch.js 的 mapDomains+artistBlocked），不下载音频
8. 【推荐】灰度 `replicaMode` 默认关；tier_config 加 tier=4（flagKey 机制现成）

## 三、服务端改动（文件级）

| 文件 | 改动 |
|---|---|
| `CONTRACTS.md` | 追加 `## v5.7 复刻（风格画像）与翻唱`，append-only，约 11 条（v5.7.1 定义边界 / .2 三来源与上传规格 / .3 analyze job / .4 复刻谱 schema / .5 词表封闭 / .6 feedback→意图卡 / .7 lineage='replica' / .8 主权可删 / .9 降级诚实 / .10 翻唱 / .11 tier=4 灰度） |
| `contract/routes.json` | 新端点登记（verify_routes 双向对账） |
| `core/appconfig.js` | FLAG_KEYS+='replicaMode'，默认关 |
| `core/store.js` | MIGRATIONS v22：`replica_profiles(id,user_id,source_kind,source_ref,title,features_json,bpm_est,summary,confidence,degraded,created_at)` |
| `api/replica.js` ★新 | POST `/v1/replica/source/upload`（mp3/wav/m4a ≤20MB，魔数+sha256+72h TTL，kind='replica_source'，照抄 mvImage 模板）；POST `/v1/replica/analyze`（work/upload→202 派分析 job；web→服务端同步搜+归纳）；GET/DELETE `/v1/replica/profiles`；POST `/v1/replica/profiles/:id/feedback`（建意图卡，gen_params 预填） |
| `api/intent.js` | 抽 `createIntentInternal(user, prefill)` 复用；askBudgetFor 加 `mode==='replica'→3` |
| `api/works.js` | lineage 白名单 +'replica'（works.js:225）；adopt 写 gen_params.replica={profile_id,source} |
| `lanes/index.js` | `replica_analyze` 登记 + per-type timeout 300s（双处登记纪律） |
| `src/executor/lanes/analyze.js` ★新 | work/upload→读音频→POST :8191 /asr（复用 intent lane 模式）→raw 特征 complete；**EXECUTOR_MOCK 产确定性假特征**（mock 先行纪律）；ASR 挂→诚实 fallback |
| `completeReplica`（engine.js 分流） | LLM chatToolCall 归纳→catalog 映射（复用 websearch.js mapDomains/artistBlocked）→写 profile；LLM 不可达→规则画像+degraded |

## 四、端侧改动（Flutter）

| 文件 | 改动 |
|---|---|
| `tier_config.dart` | + tier=4 spec（flagKey 'replicaMode'，色用 CreationPalette.cyan）；`resolveStoredTier` 上界扩到 4 |
| `create_page.dart` | **完成 tier_config 数据驱动接线**（现状是欠账：tabs 仍硬编 3 档、resolveStoredTier 零调用点、tier=3 残留回落路径错）——这是 tier=4 的前置，一并收口 |
| `features/creation/shell_replica.dart` ★新 | 来源三选（曲库选歌/上传/搜歌名）→ 自由反馈输入 → 分析进度 → **复刻谱卡**（四域 chips + 摘要 + 「估」标注 + 可改）→ 复用 IntentFlowPanel 收敛 → 生成 |
| `me_page.dart` + 新偏好页 | 「我的 → 复刻偏好」：谱列表/删除/「用这个风格再写一首」（persona_page 范式） |
| `work_detail_page.dart` | 自己的作品加「翻唱」入口：选人格 + 强度 → cover op |
| `api_client.dart`/`models.dart` | replica 方法组 + Profile 模型 |

## 五、验收（新套件 `test/acceptance/v38_replica.test.js`，mock 先行无 GPU 全绿）

核心断言：①灰度关→tier4 隐藏+端点 404；②work 源 mock 分析→profile 词表全在 catalog 内；③上传魔数/sha256/超限/TTL；④web 源「像某歌手」→artist_blocked+诚实话术+四域受控（V35-⑰ 同款写法）；⑤feedback→意图卡 gen_params 预填、≤3 题；⑥派单 lineage='replica'、ai_label=1、计费=per_candidate×count、Σdelta==balance；⑦profile 他人 403 可删；⑧**全库搜不到歌词原文**；⑨LLM 不可达→规则画像 degraded 不装忙；⑩tier=4 持久化与残留回落（端侧 widget 测试）。

## 六、分期与风险

**P0** 契约+迁移+flag（0.5d）→ **P1** 服务端全链（2d）→ **P2** 端侧含 tier 接线收口（2d）→ **P3** 翻唱入口（0.5d）→ **P4** v38+verify.sh 全绿（1d）。约 6 人日。

已知风险：SenseVoice 设计目标 ≤60s 语音，整首歌未实测——一期限 ≤240s + lane 超时 + 诚实降级，真机首验即测；mp3 无服务端时长解析（只精确限 m4a/wav，mp3 按大小粗限）；无 DSP 故 BPM 是估的（已标「估」）。

**等待你拍板**：上面 8 个决策点 + 整体方案。批准后我按契约先行开工（先写 CONTRACTS.md v5.7，你过目再动代码）。