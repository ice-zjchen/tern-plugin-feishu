# tern-plugin-feishu 重构提案：从「单消息队列」到「Topic 聚合工作台」

> 状态：**决策已确认，可进入实施规划**  
> 日期：2026-11-25

## 1. 已确认的核心决策

| 决策项 | 已确认方案 | 对架构的约束 |
|---|---|---|
| **1. 采集范围** | **在 Settings 中可配置** | 通过 `schema.luau` 提供范围模式（全部未免打扰群+私聊 / 最近活跃 Top N / 指定关键词或会话列表）及对应上限，配合已有 `hide_muted` / `ignore_keywords` / 会话规则做前置剪枝。 |
| **2. 建 Topic 阈值** | **只要能形成明确事件都创建 Topic** | 即使没有 `@我` 或私聊，只要消息微簇构成明确议题/事件即新建 `Topic`（标注涉我程度 `direct` / `ambient`），再交由 Workspace 研判分流为 `deep` / `reply` / `fyi`（可忽略）。 |
| **3. 历史关联策略** | **生成新 Topic，并标注关联的历史 Topic** | 已完结（`archived` / `replied`）的 Topic 不再被新消息重新打开或篡改历史；Topicizer 若命中已归档 Topic，则创建**新 Topic**，并写入 `related_topics` 关联链接，在详情区展示历史结论与任务引用。 |
| **4. 演进方式** | **一次性重构（直接切至 Topic 模型 + 快照 v4）** | 全量替换 `Matter` 为 `Topic`（覆盖 `core/`、`app/`、`services/`、`ui/`、`prompts/`、`tests/`），提供 v1/v2/v3 → v4 的无损静态快照迁移（1 条历史 `Matter` 迁为 1 个初始 `Topic`）。 |

---

## 2. 背景与问题诊断

当前插件以 **单条触发消息（`Matter`）** 为一等公民：

- **数据入口窄**：[`fetch.run`](../src/app/fetch.luau) 仅通过 `lark.search`（`im +messages-search`）检索 `--is-at-me`、`--chat-type p2p` 和 `--sender <stars>` 三类来源，无法覆盖未被显式 `@` 但正在群内发酵的讨论。
- **聚合纯靠机械时间窗**：[`matter.merge`](../src/core/matter.luau) 只按「同群 + 同发送者 + `@我` + `BURST_SECONDS`（10 分钟）/ `REPLY_BACK_SECONDS`（30 分钟）」折叠，或把私聊按 `chat_id` 折叠为最新一条。
- **AI 会话粒度过细且昂贵**：[`ai.analyze`](../src/services/ai.luau) 为每个 `Matter` 单独启动加载业务 Workspace（`AGENTS.md`、Skills、工具）的 `omp -p` 会话。

重构后的工作台将以 **跨群 / 跨私聊的语义议题（`Topic`）** 为一等公民：左侧展示从聊天流持续聚合成的待处理 Topic，中间呈现议题结论、多目标回复或任务卡片，右侧展示按群聚合的原始消息证据流。

---

## 3. 范式对比：现状 `Matter` vs 目标 `Topic`

| 维度 | 现状（`Matter`） | 目标（`Topic`） |
|---|---|---|
| **核心实体** | 单条触发消息 + 同人连续 `@` 折叠 | 跨群 / 跨私聊的语义议题（`Topic`） |
| **消息来源** | 仅 `@我`、`p2p`、星标发送者 | 按 Settings 配置拉取全量活跃群 + 私聊增量流（`@我`/私聊/星标作为强信号） |
| **聚合方式** | 固定时间窗（10 分钟 / 30 分钟） | 回复链/实体确定性成簇 + **轻量级增量主题聚类（Topicizer）** |
| **AI 管线** | 每条直接拉起 Workspace `omp` | **两阶段分离**：隔离轻量 `Topicizer` 聚类降噪 → Workspace `omp` 深度研判 |
| **输出动作** | 单一回复稿 或 单一任务 | 议题级结论 + **绑定目标群/原消息的回复（支持多目标）** 或 **跨群证据任务** |
| **历史延续** | 同人在窗口内再 `@` 强行重开原事项 | **已完结 Topic 不可变**；新动态生成新 Topic 并挂接 `related_topics` 历史索引 |
| **生命周期** | 仅靠用户手动归档 | 群内他人已解决 / 你已在飞书回复时自动标记提示，快速收敛队列 |

---

## 4. 整体架构设计（五层流水线）

继续保持 Tern `host` / `window` 双端职责分离、纯 `core/` 状态机与 `effect` 驱动模式（见 [`ARCHITECTURE.md`](../ARCHITECTURE.md)）：

```mermaid
flowchart LR
  A["1. 多源增量采集<br/>(+chat-list + +chat-messages-list)"] --> B["2. 确定性成簇与剪枝<br/>(core/chunker)"]
  B --> C["3. 轻量增量主题聚类<br/>(services/topicizer · 隔离阶段)"]
  C --> D["4. Topic 深度研判<br/>(Workspace omp · ai.analyze)"]
  D --> E["5. 三栏 Topic 工作台<br/>(ui/queue · detail · thread)"]
```

### 4.1 第一层：多源增量采集（`app/fetch` + `services/lark`）

结合 `lark-cli` 现有能力实现可控的“全量聊天采集”：

1. **Settings 配置项（[`src/shared/schema.luau`](../src/shared/schema.luau)）**：
   - `chat_scope`：`all_unmuted`（全部未免打扰群 + 私聊）/ `recent_active`（最近活跃 Top N）/ `whitelist`（仅匹配关键词或规则的会话）/ `mentions_only`（回退兼容仅 `@我`/私聊/星标）；
   - `chat_limit`：单次刷新扫描的活跃会话上限（如 `10 / 20 / 50 / 100`）；
   - `chat_whitelist`：白名单关键词/会话列表（`chat_scope == "whitelist"` 时生效）；
   - `model_cluster`：Topicizer 专用轻量模型（留空用默认模型，推荐配置快模型如 `@smol`）；
   - `topic_history_days`：已完结 Topic 参与历史关联检索的回看天数（如 `7 / 14 / 30`）。
2. **会话发现与前置剪枝**：
   - `recent_active` 使用 `lark-cli im +chat-list --as user --types=p2p,group --sort active_time`，按配置加 `--exclude-muted`，过滤后取前 `chat_limit` 个。`all_unmuted` 按创建时间分页并排除免打扰会话；`chat_limit` 是每轮预算而非总数。持久化下一页 token，以剩余预算限制页大小；到末页才从头开始。`+messages-search` 补充预算之外的 `@我` / 星标消息，同样执行屏蔽规则。
   - 拉取消息前先套用本地规则（`hide` 会话、`ignore_keywords`、`hide_muted`），被屏蔽的群**不拉取消息列表、不进 AI**。
3. **分会话增量拉取与事务边界**：
   - `chat_watermarks[chat_id]` 是该会话历史**完整拉取并持久化**的连续时间区间终点，不是消息 ID，也不是聚类进度。首次从配置的回看起点开始；此后从已提交时间向前重叠一秒，固定本轮 `--end`，用 `--order asc` 遍历所有页。同一秒内的消息按 ID 去重，不比较 ID 大小。
   - 保留 `message_id`、`root_id`、`parent_id`、`mentions`、图片 key、`sender_type`、`create_time` 与 `message_app_link`；
   - 每页先将未见消息持久化到 `pending_clusters`；最后一页与区间终点在同一快照提交（空区间也可推进）。截断、翻页失败或重载只从旧边界重读；已落盘的 pending、Topic 证据和噪声收据按 `message_id` 去重。噪声收据至少保留到该消息不再落入历史重读及搜索回看范围。搜索命中、机器人事件、聚类回包都不能推进历史时间边界。
   - **正文去重与机器人授权去重分离**：`im +messages-search` 兜底与 `im +chat-messages-list` 增量统一按 `message_id` 做**消息正文入库去重**；`@机器人` 授权必须使用独立的 `bot_seen[profile .. ":" .. command_message_id]` 检查点（见 §4.4 D）。普通消息入口先读到指令消息时**不得**阻塞后续经验证的 `bot-event` 授权，普通消息也**不得**反向补授权。

---

### 4.2 第二层：确定性成簇（拟新增 `src/core/chunker.luau`）

纯 Luau 函数在本地对新增消息做零模型成本的打包（**Message Cluster**）：

1. **回复链强绑定（尊重人工拆合约束）**：同群内共享同一 `root_id` 或存在 `parent_id` 引用关系的发言直接合入同一微簇；若用户曾人工把某个 `root_id` 下的讨论拆分为不同 Topic，则命中 `thread_route_overrides` 时不再被确定性规则吸回原 Topic；
2. **无回复链消息保持独立路由 ID**：不共享 `root_id` / `parent_id` 的连续发言**不再按固定时间窗强行折叠为单一 `cluster_id`**（避免把“报故障”和“排班通知”等相邻不同话题锁死在一起）；它们各自保留独立路由 ID，仅在调用 `Topicizer` 时按同群时间序批量传输，由模型通过同批同一个 `topic_id` / `temp_id` 决定是否合入同一 Topic；
3. **显式实体抽取**：提取群消息里的飞书文档/表格/Wiki token、工单号、PR/Issue 链接、报错关键码，写入 `cluster.entities`，辅助聚类与有界召回。

---

### 4.3 第三层：轻量增量主题聚类——Topicizer（拟新增 `src/services/topicizer.luau`）

沿用 [`src/services/stage.luau`](../src/services/stage.luau) 的**隔离阶段**机制，新增 Purpose `"cluster"`：独立 cwd、禁用业务上下文/Rules/Skills/Extensions、`--no-tools`、`--no-session`，仅保留全局模型与认证配置。
`cluster` 必须加载显式 `stage_guard`，工具白名单为空；启动及注册表刷新后均拒绝 MCP、动态工具和内建工具。`--no-tools` 单独使用不构成该边界。

- **有界输入载荷与快照元数据（可控成本与防漂移）**：
  1. **有界候选活跃 Topic（`active_topics`）**：禁止全量输入所有 `pending` / `doing` / `snoozed` / `handoff` 及静默吸收中的 Topic。先按**强关联特征**（同 `chat_id`、共享 `entities`、共享 `participants`）召回，再用**近期活跃 Top-K**（按时间衰减）补足，设置明确候选上限（如 `N <= 30`）；摘要卡片为 `{ id, title, summary, entities, chat_ids, participants, last_time, status }`，并在运行时记录发送时刻各候选的 `{ id, context_epoch, disposition }` 校验快照；
  2. **有界近期已完结 Topic（`settled_topics`）**：在 `topic_history_days` 内按同样召回策略取有界 Top-M（如 `M <= 20`）`archived` / `replied` 摘要：`{ id, title, summary, entities, settled_at }`；
  3. **人工拆合约束（`split_constraints`）**：与本批候选相关的“禁止合回”Topic 对及拆分提示；
  4. **待分配单元列表（`clusters`）**：从持久化 `pending_clusters` 中按单批消息数 / token 上限切分本轮批次（每个单元为回复链微簇或单条无回复链消息，附带群名、发送者、时间、`@我` 标记、实体和正文）；积压时按时间窗分批调度推进。
- **输出指令与批内原子校验**：
  - 支持**批内临时 Topic ID**（如 `temp_id: "new_1"`）：跨群首次讨论同一事件或同群多条无回复链消息同题时，前面的单元 `create` 声明 `temp_id`，同批后续单元可通过 `attach` 引用该 `temp_id` 合并建单：
    - `attach`：并入已有 `active_topics` 或本批前置 `create` 声明的 `temp_id`（允许跨群/跨私聊合并）；
    - `create`：形成新事件，创建新 `Topic`（给出 `temp_id`、`title`、`summary_seed`、`entities`，若与 `settled_topics` 有关联则填写 `related_topic_ids` 列表与关联原因）；
    - `noise`：纯闲聊/寒暄/无明确议题的群水贴；不建 Topic，保留 §4.1 的去重收据。
    - `resolve_hint`：随微簇附带标记——群内讨论已由他人解决或你本人已在飞书回应，给对应 `Topic` 挂上完结提示。
  - **提交校验**：每个输入 `cluster_id` 恰好分配一次；`temp_id` 批内唯一、不得与已有 ID 冲突，拒绝前向引用和未知引用。`cluster_gen` 须匹配，输入仍待处理。按提交时的机器人边界、`split_constraints` 和候选快照重新核对目标：已完结、被移除、`context_epoch` 或静默状态变化均拒绝旧路由。整批有效才在同一快照更新 Topic 或噪声收据并移除对应 pending；否则不消费任何单元，按当前状态重新路由。此事务不写历史水位。
- **静默 Topic 与重型分析调度原则**：
  - `Topicizer` 可按较短防抖（如 30–60 秒）批量归并新消息；
  - 若微簇被路由到处于**静默（`muted`）**状态的 Topic，仅记录去重并追加静态证据片段，**不恢复提醒、不更新 UI 未读曝光、不触发 Workspace `omp` 分析**（`@机器人` 显式指令除外，走 §4.4 D 独立受保护通道）；
  - 新建的 Topic 或收到实质性新消息的活跃 Topic 进入第四层 Workspace 研判队列；若 Topicizer 判断某条消息属于 `ambient`（无 `@我`）且仅补充了背景信息未改变结论，可标注动态但不必每次重复重跑 `omp`（也可在 UI 中手动按 `r` 刷新分析）。

---

### 4.4 第四层：Topic 数据模型、深度研判与安全边界

#### A. 核心数据模型 `Topic`（替换 [`src/core/types.luau`](../src/core/types.luau) 中的 `Matter`）

```text
Topic
├── id / revision / context_epoch / title / created_at / updated_at
├── buckets: { [chat_id]: ChatBucket }
│     ├── chat_id / chat_name / chat_type
│     ├── message_ids / trigger_ids / latest_time / latest_link
│     ├── unread_count / watermark (上次成功完成 Workspace omp 研判的消息 ID)
│     └── messages: { ThreadMessage } (按群缓存的相关消息切片)
├── signals: { mentions_me, has_dm, has_bot_cmd, starred_count, participants, entities }
├── involvement: "direct" | "ambient"   -- 是否直接 @我 / 私聊 / @机器人 / 星标
├── related_topics: { { id, title, settled_at, reason } } -- 关联的历史已完结 Topic
├── resolution_hint: string?            -- 如 "他人可能已回复解决" / "你已在 <群名> 回复"
├── reply_targets: {                    -- 多目标独立回复状态机
│     { target_id, chat_id, chat_name, reply_to_id, link,
│       draft, edit, cited_chat_ids, status, handoff_at, spoken, based_on_revision }
│   }                                   -- status: nil | "handoff" | "replied" | "dismissed"
├── analysis: Analysis                  -- 统一判断 (kind/pri/summary/why/drafts/task/risk/session)
├── disposition: Disposition?           -- nil / handoff / snoozed / doing / archived / replied / muted
├── task / edits / talk / context       -- edits 仅保留 { task, workspace }；回复 edit 归属各 reply_target
└── bot_profile / instruction / auto_task -- 专用机器人安全隔离字段
```

- **多目标完结推导与队列状态规则**：
  - 复制/跳转某个目标仅将该目标的 `status` 置为 `"handoff"` 并记录 `handoff_at`（用于分目标 `spoken` 轮询，不能直接视为 `"replied"`）；`spoken` 检测（同群自己发言）**仅记录线索并提示“检测到可能的回复，请确认”，绝不自动将目标置为 `"replied"`**，必须由用户显式确认后才转为 `"replied"`；
  - 自动推导 Topic 完结（`replied`）**必须同时满足**：无进行中任务、**至少存在 1 个有效回复目标（`#reply_targets > 0`）**，且所有有效 `reply_targets` 均处于 `"replied"` / `"dismissed"`；刚创建、尚未研判或没有任何回复目标的 Topic **绝不自动推导为完结**，只能由用户手动 `archived`（或无目标时手动完结）；
  - 任一目标仍待处理（`status == nil`）时，Topic 留在待处理队列，不进入整体 `handoff`。按 `(chat_id, reply_to_id)` 匹配已有目标并沿用 `target_id`；模型只能更新 `draft`，不得清空 `edit`、重开已处理目标或删除带人工状态的目标。即使新消息来自正在编辑的目标群，也只提示有新建议，由用户决定是否替换。

#### B. 快照格式与迁移（[`src/core/snapshot.luau`](../src/core/snapshot.luau)）

- 快照版本从 **v3 一次性升级到 v4**：
  - 顶层保存 `topics`、ISO 时间边界 `chat_watermarks`、全量会话轮转的下一页 token、`pending_clusters`、`split_constraints`（含 `thread_route_overrides`）、正文去重 `seen_message_ids` 和按 profile 隔离的指令收据 `bot_seen`。
  - `v1 / v2 / v3 → v4` 自动迁移：每条历史 `Matter` 无损转换为 1 个单 `ChatBucket`、最多 1 个 `reply_target` 的 `Topic`，保留原有的 `id`、`revision`、`analysis`（含 `session` 与 `judgment`）、`disposition`、`task`、`edits`、`talk`、`bot_profile` 及 `workbench-events/` 关联。

#### C. Workspace 研判与任务交接（[`src/services/ai.luau`](../src/services/ai.luau) + [`src/core/context.luau`](../src/core/context.luau)）

1. **Workspace 研判（`ai.analyze`）、水位边界与对外草稿隔离**：
   - 输入构造为：Topic 基本信息 + 关联的历史 Topic 摘要（`related_topics`）+ **按群分组的增量消息块**（每条带 `chat_id`、`message_id`、`sender`、`是否 @我`）+ 今日日程 + `self.open_id`；
   - **严格提交语义（“喂过消息”≠“分析成功”）**：发起 `ai.analyze` 时记录请求快照 `{ gen, revision, context_epoch, input_watermarks }`，**严禁在发请求时提前推进 `ChatBucket.watermark`**；只有当模型成功返回且校验 `gen`、`topic.revision` 与 `context_epoch` 均匹配时，才将各群 `bucket.watermark` 推进到本次实际喂入的 `input_watermarks[chat_id]`。若在途期间收到新消息（`revision` 递增并标记 `reanalyze`）、分析失败或手动停止，水位保持不变，后续重跑或续接不会遗漏未成功研判的上下文；
   - **会话与水位同寿命**：拆合或静默时递增 `context_epoch`、作废在途研判、释放 `analysis.session` 并清空该 Topic **所有桶**的分析水位，不改变历史采集进度。只有续接同一有效 session 才发送成功水位之后的增量。解除静默、无法续接或其他新建 session 的首次研判从当前各桶证据重建上下文，包含静默期间吸收的消息；成功接纳后才建立新水位。
   - **跨群草稿信息边界（“能看什么”≠“能对谁说”）**：`ai.analyze` 允许综合私聊与多个群生成**供本人阅读**的 Topic 级 `summary`、`why` 与 `task`；但每个回复目标的**对外草稿（`reply_targets[].draft`）默认只能依据该目标所属会话 `buckets[target.chat_id]` 的消息与上下文生成**（严禁把私聊或 A 群内部讨论自动写进 B 群对外回复稿）。若确实需要跨会话同步信息，必须由用户在 UI 中显式勾选引用来源（写入 `target.cited_chat_ids`）后再带入对应证据重新生成草稿；
   - 跨群研判仅输出本人可见的结论、任务、风险及回复定位 `{chat_id, reply_to_id}`，不输出对外正文；代码校验定位属于当前 Topic。每个目标另起隔离、无工具、无历史的起草调用，仅传目标消息与用户为该目标选入的会话证据，不传跨群摘要、历史 session 或其他群稿。回包校验目标、修订号和引用范围后只写 `draft`；来源选择变化立即失效旧建议和在途回包。
2. **任务上下文评估（`ai.prepare_task`）**：
   - 继续使用 `materials` + `discussion` 两项独立需求判定；
   - 当任务需要读取原消息材料或讨论时，[`ai.task_prompt`](../src/services/ai.luau) 输出**跨多个群的精准定位列表**（`chat_id` + `message_id`），依然坚持“无缺口不乱附无关聊天”。
3. **跨端协议与结构化事件（[`src/shared/bridge.luau`](../src/shared/bridge.luau) + [`src/services/events.luau`](../src/services/events.luau)）**：
   - 保持 `task-request:<id>`、`task-state:<id>` 与 `workbench-events/` v1 协议结构兼容，将主题 ID 映射至 `matter_id` 字段（或平滑扩展 `topic_id`），确保下游记忆采集器无感衔接。

#### D. `@机器人` 安全隔离边界（不可妥协）

- 严格遵守 [`ARCHITECTURE.md`](../ARCHITECTURE.md) 的信任边界：**只有已绑定本人的 `@机器人` 指令可携带 `user_instruction` 并触发 `auto_task`**；
- **双轨去重与到达顺序不变量**：
  - 普通消息历史（`+chat-messages-list` / `+messages-search`）的 `seen_message_ids` 仅代表“消息正文已入库”，**绝不写入或消费 `bot_seen`**；机器人授权去重按 `bot_seen[profile .. ":" .. command_message_id]` 独立持久化；
  - 可信事件经身份、绑定及指令目标校验后，将 `bot_seen` 收据与受保护 Topic 在同一持久化事务中登记，再按现有请求号认领协议交接任务；未通过校验的事件不写授权收据。
  - 无论“普通历史先到、机器人事件后到”、“机器人事件先到、普通历史后到”，还是机器人事件重复投递，结果均为**正文不重复建普通单、且最多一次可信授权**；
- **防跨群劫持规则**：
  - `@机器人` 指令默认创建独立受保护的 Topic（锁定 `bot_owner` 指令槽位），**不允许普通群聊消息通过 Topicizer 自动并入并修改该 Topic 的 `task.prompt` / `workspace` 或触发 `auto_task`**；
  - 若用户手动把其他群聊消息合并进某个机器人 Topic，一旦外部第三方消息进入，立即取消 `auto_task` 自动执行资格，降级为人工确认启动。

---

### 4.5 第五层：三栏 Workbench UI 与纠偏交互（[`src/ui/`](../src/ui/inbox.luau)）

1. **左侧 Topic 队列（[`src/ui/queue.luau`](../src/ui/queue.luau)）**：
   - **筛选器**：`全部` / `涉及我(@我·私聊)` / `仅群发现` / `跨群`（顶部阶段标签维持 `待处理 / 处理中 / 稍后 / 已处理 / 可忽略 / @机器人`）。
   - **Topic 列表行**：
     - 第 1 行：`[P0] <Topic 标题 / 一句话现状>` + 未读标记 `●`
     - 第 2 行：`3 个群 · 14 条 · @我 2 · 张三, 李四` + 状态标签（`待执行` / `待回复` / `可能已解决` / `任务执行中`）
2. **中间 Topic 决策区（[`src/ui/detail.luau`](../src/ui/detail.luau)）**：
   - **Topic 脉络头**：展示覆盖群聊标签、关键参与者、以及**关联的历史 Topic 徽标**（点击可预览或跳转查看历史结论）；
   - **目标明确的多群回复区**：按 `reply_targets` 逐目标展示“回复到 `<群名>`（针对张某消息）”、独立编辑稿、独立状态标签（待回复 / `handoff` 待确认 / 已回复）、`spoken` 线索提示（仅提示不自动标为已回复）、单个目标的「确认已回复」操作，以及「显式引用其他会话证据起草」选入开关；`a` / `c` 一键复制并跳到对应飞书会话/消息（仅推进该目标为 `handoff`，不直接标记为已回复）；
   - **解决提示条**：当存在 `resolution_hint` 时，在顶部给出黄色提示及一键「确认完成并归档」按钮；
   - **人工纠偏与静默生命周期**：
     - 通过 `/` 对话或快捷操作支持：**拆出选中消息为新 Topic**、**合并到指定 Topic**、**按 Topic 静默（`muted`）**；
     - **持久拆合约束**：拆分或合并后持久化记录禁止合并约束与 `thread_route_overrides`，并重置相关 Topic 的 `session` / `watermark`（防止下一轮 `chunker` 或 `Topicizer` 把话题重新合回，也防止旧分析回包污染）；
     - **静默 Topic 语义**：将 `disposition` 设为 `"muted"` 并释放旧 `analysis.session`，**停止 UI 待办曝光、停止通知、停止后续 Workspace `omp` 分析**；在 `可忽略` 视图中带 `已静默` 标记保留入口以便随时解除静默或手动归档，并在 `topic_history_days` 生命周期内**继续保留在 `Topicizer` 有界候选索引中**以静默吸收同话题新消息（避免新发言重新建出同名 Topic），到期自动归档清理。
3. **右侧跨群原始证据流（[`src/ui/thread.luau`](../src/ui/thread.luau)）**：
   - 支持切换 **「按群分组」**（每个群一个可折叠块，顶部带 `在飞书打开`）与 **「统一时间线」**（每条消息带 `[群名]` 来源标签）；
   - 继续支持图片内联加载放大、触发消息（`@我` / 关键发言）高亮，以及大列表弹窗查看全部证据。

---

## 5. 模块级一次性重构实施路线

| 阶段 | 涉及文件 | 改造内容 |
|---|---|---|
| **1. 核心模型与快照** | `src/core/types.luau`、`src/core/snapshot.luau`、`src/shared/schema.luau` | 定义 `Topic` / `ChatBucket` / `MessageCluster` / 多目标 `reply_targets`；新增 Settings 采集与聚类配置；实现 v3→v4 迁移（含 `pending_clusters` 与 `split_constraints`）及完整校验。 |
| **2. 成簇、状态与视图** | 新增 `src/core/chunker.luau`；重构 `src/core/matter.luau` → `topic.luau`、`status.luau`、`views.luau`、`judgment.luau` | 实现回复链成簇（无回复链保留独立路由 ID）、拆合路由覆盖与正文去重、Topic 合并与历史关联更新、多目标回复（`spoken` 仅提示不自动完结，空目标不误完结）与静默状态机。 |
| **3. 采集与聚类服务** | `src/services/lark.luau`、`src/app/fetch.luau`、`src/services/stage.luau`、`src/services/omp.luau`、新增 `src/services/topicizer.luau`、`prompts/cluster.md` | 接入 `+chat-list` 与分群事务水位拉取；在 `stage.luau` 增加隔离阶段 `cluster`；实现有界召回、批内临时 ID 解析、提交时过期状态检查与原子提交。 |
| **4. 研判、事件循环与安全** | `src/services/ai.luau`、`prompts/analysis.md`、`prompts/chat.md`、`src/core/update.luau`、`src/app/runtime.luau`、`src/app/bot.luau` | 升级多群增量 `ai.analyze`（成功提交水位、`context_epoch` 保护、对外草稿默认按目标会话隔离）与多群定位 `prepare_task`；重做 `update.luau` 事件机（拆分/合并/静默）；实现双轨去重与 `@机器人` 隔离。 |
| **5. UI 渲染与交互** | `src/ui/queue.luau`、`src/ui/detail.luau`、`src/ui/thread.luau`、`src/ui/layout.luau`、`src/ui/input.luau`、`styles/inbox.css` | 改造左栏 Topic 队列、中栏多目标独立回复（含跨来源引用选入）与历史 Topic 关联卡片、右栏按群/时间线双视图及人工拆合/静默交互。 |
| **6. 文档与测试回归** | `ARCHITECTURE.md`、`README.md`、`tests/*.spec.luau`、`tests/*.spec.mjs` | 重写并补齐事务水位、批内临时 ID 与过期提交冲突、跨群草稿隔离、双轨去重两种到达顺序、空目标不误完结、`spoken` 仅提示、持久化拆合/静默与有界召回测试；全量跑通 `scripts/check.sh`。 |

**必须通过的验收场景（独立临时环境）**

- 搜索先命中 10:10 的消息，历史随后拉取 10:00–10:10；同秒跨页、中页失败、重载及乱序消费 pending 后，区间内每条消息仍只路由一次。全量会话超过两轮预算时，末页仍被扫描。
- 同批两个独立消息可以异题，也可引用同一前置 `temp_id`。重复声明、前向引用、回包前归档/拆分/静默均不得部分提交。聚类期间注册的新 MCP 工具不可调用。
- 同群两个目标收到一次本人发言，只显示线索；人工确认其中一个不改变另一个。零目标不自动完结。旧分析回包不提交水位；新分析返回时，正在编辑的同目标仍保留人工稿。
- A 群、B 群、私聊各放入唯一标记；检查 B 群起草调用的实际输入不含另外两处标记或共享 session。显式选入 A 后仅增加 A；撤销选择后旧回包不能恢复旧建议。
- 对同一指令交换普通历史与可信机器人事件到达顺序，再重投并重载：只登记一次授权；只有普通历史时不授权。命中静默话题也不改变结果。
- 静默期间吸收证据不触发分析；解除后第一次调用无旧 session，输入包含静默前后的证据。模拟旧回包迟到，不得写入新水位。
