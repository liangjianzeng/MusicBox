# P0-1 MV 端到端真跑报告（2026-11-29，lead）

探针账号：游客 `u_ad3cb63b0c7a68442ce5`（我自己新开的 device_key，不与他人共用）
作品 `w_dae5a298f1eca07d4678`（我手写歌词，走 `POST /v1/works/generate` 真生成 → `adopt`）
项目 `mvp_4a5d5498ef1c6ac889a4`（kind=`vocal` 带词主路径，1 个演唱镜）

## 一、结论

1. **①→⑥ 状态机第一次全绿跑通**：生成→adopt→建项→定妆照→定妆视频→角度帧机检→拍板固化→分镜→样片+报价→开机→镜头→合成。
   成片：`http://100.81.83.59:7901/f/2026-11/f_ed1121ce10b092146c4e.mp4`
   实测 `h264 720×1280 + aac，8.000s，1746557B，md5 1942cc14…`，`compose done` 12 秒，`project.status=ready`。
2. **但成片是废片**（亲眼验帧 `/tmp/mv_final_f2.png`）：画面是**两盘食物**，没有女主角；画面上烧着**乱码中文**「演唱氙国·钥匙转动 零点十七分 冰莉嗡一声 替我打了个招」+ 底部「夜晚氛围·演唱推进 … 景别运镜|中彪」。
   **内容在④分镜关键帧那一步就已经毁掉**，`realShot` 只是把坏图动起来（`lanes/mv.js:993` prompt 只用 `shot.singing/motion`，画面来自 `shot.first_frame`）。
3. **真实花费 180⚡**（你批的 40–80⚡，超 2.2 倍）。分项：music 30 / cast_image 10 / cast_video 20 / storyboard 5 / preview 5 / **shot 80（含我重复派单的 40）** / lipsync 20（孤儿，已取消）/ compose 10。其中 **60⚡ 是我自己的重复动作与孤儿任务**（已在库里标注 canceled 并说明原因）。第一次 storyboard 的 75⚡ 失败后**已自动退款**（fail 回队退款生效 ✓）。

## 二、卡点清单（按"该先修哪个"排序，全部带证据）

| # | 缺陷 | 证据 | 归属 | 建议修法 |
|---|---|---|---|---|
| RC1 | **歌词原文被拼进画面描述** `mv_shots.desc`，任何把它喂给图像模型的路径都会把字烧进画面 | `desc="夜晚氛围·演唱推进：钥匙转动 零点十七分；冰箱嗡一声 替我打了个招呼"`，`camera="中景"` | 服务端剧本编译（`api/mv.js` 分镜编译 / suggest） | `desc` 只准写可拍摄物（谁/在哪/做什么/光/镜位），歌词只能进 `lyric_from/to`；配 V49 式判词：desc 命中歌词子串即失败 |
| RC2 | **角色镜关键帧没有禁字约束**：cast 路径有 `CAST_TEXT_PROMPT`（no text/caption/poster），storyboard 路径没有 | 帧图出现海报排版 + 标题卡 + 底部标签条 | 我的线 `executor/lanes/mv.js` `realStoryboard` | 把 `CAST_TEXT_PROMPT` 同族的"画面禁字/禁排版"负向约束加到关键帧模板；判词断言**发出去的 PROMPT 里含禁字串** |
| RC3 | **facegate 503 被静默吞掉、透传原图交付**（身份一致性等于没做） | 执行器日志 `facegate /swap 返回 503（透传原图）`；cast_image 另有 `no_reference_portrait` | 我的线 `lanes/mv.js` + facegate 服务 | 按"不许静默降级"：503 要落 `notes` + 任务 note 明写「身份未校验」，严格模式下失败；判词用私有实例打 503 断言 |
| RC4 | **lipsync 挂起期结构性死锁**：歌唱曲演唱镜强制派生 `mv_lipsync`，无执行器认领 → 父镜头永挂 `running/90`、白扣 20⚡ | `j_36ea554ad2beb800bae6 status=queued credits_cost=20 parent=j_be0eb837…`；`core/engine.js:549` | 服务端 `core/engine.js` + 派单策略 | lipsync SUSPENDED 期间派单侧带 `skip_lipsync`（服务端已支持该字段）；并给子任务加无人认领超时→退回 clipReady 交付 |
| RC5 | **成本墙**：分镜按镜计价（15 镜=75⚡）、`shoot` 40⚡/镜、`compose` 要求全镜成片 → 60 秒歌默认 **≈600⚡** | `MV.credits`（config.js:107-108）+ `shots.every(SHOT_DONE)` | 产品决策 | 默认镜数上限/分级（先 2–3 镜出样片再扩），或在报价卡上如实显示"全片约 N⚡" |
| RC6 | **`boot` 与 `shoot` 两条派单路径不去重** → 同一镜双扣（我这轮真烧了 80⚡） | `mv_shot` 两条，created_at 同秒，`j_be0e…` running + `j_0012…` queued(已取消) | 服务端 `api/mv.js` | 单镜活跃任务唯一约束（idem_key 覆盖 shot_id+script_ver）；判词：boot 后再 shoot 同镜必须 `idempotent=true` 且 0 扣费 |
| RC7 | **`castConfirm` 允许 `frame_sel` 为空仍推进 `scripting`** → 数分钟、数十 ⚡ 之后才在分镜硬炸 | 我发 `frame_urls` 时 HTTP 200 且 `viewrefs=[]`（`api/mv.js:351-364`）；App 侧正确（`mv_api_client.dart:133` 发 `frame_sel`，`mv_state.dart:465` 挡空） | 我的线 `api/mv.js` | 需要身份的拍摄项目：`viewrefs` 为空必须 400「至少勾一张角度帧」，不许推进状态；补判词 |
| RC8 | 定价不一致：`preview` 首次扣 0⚡、第二次扣 5⚡（config 写 5） | 两条 `mv_preview` 分别 0/5⚡ | 服务端派单计价 | 查 `dispatchPreviewShootCompose` 的 cost 计算与幂等分支 |

> 说明：`compose` 这次能派单是**侥幸**——`SHOT_DONE=['clipReady','synced','locked']` 把 `clipReady` 算成片；若产品要求演唱镜必须 `synced`，RC4 就会把成片彻底堵死。

## 三、我这轮自己的错（不遮）

**6 起仪器错**，全部由我自查纠正、没有一条被当成产品结论发出去：
① 读 `cast_candidates`（真名 `cast_images`）② confirm 发 `frame_urls`（真名 `frame_sel`）③ `boot` 漏 `est_ver`（报价 CAS，App 是对的 `mv_api_client.dart:179`）④ `GET /v1/mv/projects/:id/jobs`（只接受 POST）判成"无在飞任务" ⑤ 读 `job.result.candidates`（真在顶层 `candidates`）⑥ grep token 用了 `mb-` 前缀（产品发 `at_/rt_`，`mb-` 是执行器 token）判成"未登录"。
**1 起真实浪费**：`boot` 已整批派单，我又逐镜 `shoot` → 同镜双扣 40⚡（这就是 RC6 的现场，也记在我账上）。
**1 起早先错判需正式撤回**：上一轮我说「全库 0 首带词的歌」—— 错了，我的查询用 `status='done'` 过滤；真实是**带词的 draft 有 4 首，全库根本没有 done 这个状态**（`adopt` 只会产 draft，MV ①也不要求 done）。

## 三点六、步④⑤⑥ 首次判词与人眼（V52，2026-11-29 第二轮）

复盘里那句"给没通车的铁轨铺站台"有实证了：MV 判词分布原本 步①4 / 步②11 / 步③19 / **步④⑤⑥ 0**，而且三步**从没有人眼看过**。本轮新增 `src/app/test/mv_steps_golden_test.dart`（7 条）+ `test/fixtures/mv_detail_ready.json`（`GET /v1/mv/projects/:id` 原样）+ `test/fixtures/mv_mv_ready.json`（`GET /v1/mvs/:id` 原样）+ 6 张 golden。

**人眼第一次看到这三步看到的东西**（golden 用真 Noto CJK 渲染，中文可读）：

1. **RC1 在 App 层也直接可见**：步④镜卡正文就是 `夜晚氛围·演唱推进：钥匙转动 零点十七分；冰箱嗡一声 替我打了个招呼` —— 歌词被当画面描述渲染给用户，不只是 DB 里脏。
2. 步④的规则机检卡自己报了 4 条：镜头数 1 与 60s 建议区间（15±30%）偏差大、首镜建议远景钩子、**有 10 句歌词未被任何演唱镜覆盖**、镜头总时长 4s 与歌曲 60s 偏差 >10%。这些"剧本明显不对"的信号 App 早已拿到，但没有任何一处把它变成"不许开机"的门禁。
3. ⑥成片页（`MvDetailPage`）：标题/`成片就绪`角标/歌唱曲/女主角/母作品行（`夜晚 · female vocal/pop · 86 BPM` + 试听）都在，9:16 播放器在片源不可达时如实显示「成片暂不可播（片源或服务异常，可下拉刷新重试）」+ 重试。
4. **两条我眼看怀疑、被测量否掉的"缺陷"**（记下来防我再靠眼睛下结论）：
   · 怀疑占位文字对比度不够 → 实测文字 `(151,146,157)` on 背景 `(43,41,48)` = **WCAG 4.73:1，过 AA**，不成立；
   · 怀疑三行文字与「重试」按钮重叠 → 实测矩形 `361-378 / 382-398 / 412-432`，**互不重叠**（看到的是测试豆腐块图标），不成立。

**挖出来的两条现场事实（已固化为判词）**：

| 事实 | 位置 | 后果 |
|---|---|---|
| `resumeProject` 对 `ready/shooting/composing/failed/canceled` 抛 `WRONG_STATE`，只留「重试」「暂时无法恢复」 | `mv_state.dart:237-243` | ④⑤⑥ 真机验证**必须**拿 drafting/casting/scripting/previewed 态项目；已进入制作/结束的项目只能从 我的 MV → 详情页看 |
| ⑤ 的「开机开拍」在「下一步」之后的子阶段，而「下一步」被样片播放器卡住 | `step_boot.dart:167/241-258` | 样片加载不出来时用户只能对着「重试」干等（硬门禁的副作用）；widget 测试无 video_player 插件桩 → **开机按钮可点态仍未被自动化覆盖，列在真机清单** |

**破坏控制（每条绿都有对应变异打红）**：

| 变异 | 结果 |
|---|---|
| A 详情页 `url: null`（不给播放器成片地址） | **V52-⑥a 红** ✓ |
| B 播放器 `placeholderHint: ''`（去掉占位提示） | **V52-⑥b（+⑥a）红** ✓ |
| C `resumeProject` 去掉 `ready` 门禁 | **V52-⑤c 红** ✓ |
| D 真客户端 `mvDetail()` 返回 `{}` | **7 条全绿 —— 无效变异**：测试注入的是 Fake 客户端，改真客户端碰不到被测路径。教训：变异必须打在**被消费的那一侧**；同理"播放器有地址"这种判词会被 `project()` 兜底吸收，所以现在两个端点喂**不同** URL 才钉得住。 |

`flutter analyze` No issues；`flutter test test/mv_steps_golden_test.dart test/mv_cast_resume_test.dart` = 12 条全绿。

## 三点七、设备轴现状（第四轮仍在同一处卡着）

`adb` 实时状态（本轮现取，不靠记忆）：小米13 `100.109.138.2:5555` **亮屏·已解锁**，但前台是 `com.musicbox.musicbox.ag5`（别的会话在用，我不抢屏）；redmi11/K40/K90 全在锁屏（redmi11 有 PIN）。安装尝试：小米13 `install -r -d` → `INSTALL_FAILED_USER_RESTRICTED`；**K40（USB）也 `INSTALL_FAILED_USER_RESTRICTED`**（早期我在这两台装成功过，说明是 MIUI「USB 安装」开关后来被关了，不是包的问题）。所以 ④⑤⑥ 的真机点屏仍是**零覆盖**，本轮用 golden 把"人眼+判词"补上了，但**它替代不了真机点屏**。

## 三点八、P0-2 冒烟脚本 oracle 校准（本轮补）

把这几轮"手工点屏"的东西资产化了（新文件，未提交）：唤醒/解锁、**前台归属检查（发现别的 musicbox 实例在前台就退让，绝不抢屏）**、包存在性检查、启动、导航、逐步截图 + manifest、DB 取证、失败退出码（2 设备不可用 / 3 未解锁 / 4 包未装 / 5 oracle 不合格 / 6 门禁未过）。

关键是 **oracle 用正负控制校准过**（不是写完就算）：

| 判据 | 健康页 | 负控制（真造出来的） | 结论 |
|---|---|---|---|
| 整行实心红带峰值 | 全部 **0**（含那张粉色 AI 卡片页，总数型判据曾在它上面误判 368） | 画入错误条 → **484** | 判据从"红像素总数"改成"整行红带峰值"后才不误伤 |
| 启用态主按钮 | 置灰页 **0** | 有启用「下一步」的页 **17977** | 能区分按钮可用/置灰 |
| 选中态像素 | 首页 **441** | 有选中卡片的页 **25275** | 能区分选中态 |
| 文字带定位 | — | 与手量完全一致：`1256-1284` 正是我点的「用这张拍定妆视频」所在行 | 坐标表可信，可按带定位点击 |

过程中修掉自己两个 bug：`[ A ] || B && C` 的 shell 结合性（inspect 模式仍被 `exit 3` 命中）、以及主按钮判据里 `254/208=1.22` 被我自己的 0.2 比值容差挡死导致恒 0。

**仍未做**：`--stage script|boot|final` 三步的真机跑（要等小米13 放行安装）。

## 四、设备侧未完成（需要你动一下手）

小米13 上我的独立包 `com.musicbox.musicbox.e2e` **装不上**：`INSTALL_FAILED_USER_RESTRICTED`（连试 4 次，屏幕上没有可点的确认框）。
→ 请打开：**设置 → 更多共享设置/更多设置 → 开发者选项 → 「USB 安装」**（HyperOS 可能要求登录小米账号）。放行后我立刻补做 ④⑤⑥ 的真机点屏验证（那三步至今仍是**零测试零人眼验证**）。
期间我没碰另一个会话正在用的 `.mi13`/`ag5`，也没改动它们的登录态。

## 五、建议的下一步（等你拍板，我不擅自扩大战场）

1. 先修 **RC1+RC2**（歌词入 desc + 关键帧无禁字）——这是"MV 搞不赢"的真根因，且都在能出判词的位置；判词打在**真发出去的 PROMPT 与落库的 desc** 上。
2. 再修 **RC4**（lipsync 挂起期 skip_lipsync + 孤儿超时兜底），把"能出成片"变成稳定能力而不是侥幸。
3. **RC6/RC7** 各补一条契约判词（防双扣、防空 viewrefs 推进）。
4. 设备放行后补 ④⑤⑥ 真机验证 + `scripts/mv_device_smoke.sh` 资产化。
