# Topicizer 效果评测：从回复链到最终议题

评测对象是普通议题观测，不是机器人的业务研判。要分别回答三个问题：模型说了什么？生产校验接受了什么？用户最终会看到哪些议题和进展？例如，模型在正确的议题下引用了只读前缀：归因应是**非法证据**，不是“没有返回进展”。因此报告保留原始路由、逐簇拒绝和最终议题三层数据。

## 运行

原生入口只需 PATH 中的 Node.js 22 和 `luau`，不需要 npm 安装、Tern 或飞书账号。从仓库根目录运行：

```sh
node --test eval-suite/*.test.mjs
node eval-suite/run.mjs replay
node eval-suite/run.mjs replay --recording flawed
node eval-suite/run.mjs compare eval-suite/.local/replay-perfect/report.json eval-suite/.local/replay-flawed/report.json
```

`perfect` 是**手写协议正例**，不是某个模型的成绩；`flawed` 是故意注入错误的对照。`replay` 读取本地文件、启动独立 Luau 解释器，不执行 `omp`、不访问网络。相同输入的 Markdown 和 JSON 应逐字节相同；不包含本机时间、临时目录或回放耗时。原有 `scripts/check.sh` 不变；不把模型或新语料集设为插件构建前提。

需要评估**提示词对模型输出的影响**时，才显式执行 `node eval-suite/run.mjs live --model <模型名> [--case <用例名>]`。先用 `live --help` 查看参数（不调用模型）。每次 live 输出唯一的 `.local/live-编号/`，含模型名、数据和模板指纹、每批原文、请求指纹、成本和耗时；即使后续调用失败也保留此前已录结果。用 `replay --recording live-编号` 重放，单例录制须加相同 `--case`。每批实录请求指纹必须一致；不要用旧回答冒充新提示词下的模型回答。修改提示词前后各做一次 live，比较两次 `report.json` 即可。**只用本仓库合成消息；不向用例或录制中粘贴真实飞书内容。**

### Promptfoo：用同一把尺并排比较

```sh
cd eval-suite
fnm use --install-if-missing  # 或自行准备兼容 Node；版本见 .node-version / package.json
npm ci
npm run eval
npm run eval -- --case test-to-release --recording perfect --recording flawed
# 仅显式 opt-in 才调用真实模型（可能计费）：
# npm run eval:live -- --model 模型名 --case test-to-release
```

`npm run eval` 默认只跑 `perfect`。每列是一组录制，每行是完整事件；只在事件之间并发，一个事件内按到达顺序提交。`flawed` 不会因为是反例而被算通过。Promptfoo 命令在质量断言失败时退出 100，运行错误退出 1；原生 `replay` 则用于产出报告和比较。两种入口使用 `experiment.mjs` 调度同一回放与 `scoreCase`，写相同的 `report.{md,json}`，可以交叉 `compare`。Promptfoo 的 JSON/CSV 另存于 `.local/promptfoo/`，不启用遥测、分享或持久化看板；命中指标均是结构/证据匹配，不做摘要语义裁判。

**提交契约与质量成绩分开。** `node --test eval-suite/release.contract.test.mjs`（从仓库根目录）走同一 `runCase`，比较同一请求的两份响应。正例检查跨群续接，反例检查同簇但未呈现的引用被拒、运维单元仍 pending，且独立的研发确认已入题并记为 `unchanged`。两者都可通过契约测试，但反例不是一次成功提交。这个契约不进 11 个事件的质量分母。

## 边界与实现

| 层 | 输入 → 输出 | 谁负责 |
| --- | --- | --- |
| 时间线 | 同批抵达的一组消息 → 回复链、候选卡、冻结批次 | `chunker.clusters`、`cluster.next`。不以金标构造簇或候选。 |
| 观测 | 批次 → system/user 提示词 → 原始路由 | 复用 `services/topicizer.run`、`topicizer_input.build/parse`、生产模板解析及 `prompts/cluster.md`。`prompts/system.md` 的机器人主块不是本阶段系统提示词。 |
| 提交 | 可解析路由 → 接受/拒绝 → 下一批可见的模型状态 | `cluster.apply_partial`、`topic`。后续批次看到的是**预测**产生的议题、分类与进展，不是标准答案。 |
| 评测 | 实际调度单元、原始引用、最终状态 × 独立金标 → 原始计数、分数和差值 | Node 内建库；`score.mjs` 与模型调用解耦，不让模型给自己打分。 |

Luau CLI 没有宿主文件/流 API。`bridge.mjs` 把数据作为转义后的值送入临时驱动；宿主边缘由适配器提供。本地编码器稳定排序对象键，保证相同上下文可哈希；不承诺与某个 Tern JSON 编码器的键顺序相同。共享的是真实模板、字段、抽样、完整/紧凑选择、解析和提交代码，不是另一份 JS 路由实现。时区固定 UTC，初始调度秒为 `1800000000`，每批加一；消息时间另由合成时间线明确给出。

一个标注批次对应一次有界调度；不把解析失败变成无限重试。被拒单元留在报告里计错，不成为以后批次的免费重答机会。用例不得依赖后台计时器、真实抓取、服务退避、UI 或 KV。`seeds`、锁和只读前缀是**调度时已存在的状态**，不是传给模型的解题提示。
若前序预测没有提交只读前缀/继承目标，后续按实际状态调度，在 `lockWarnings` 中说明，不能凭金标补建目标。

live 使用临时 cwd、独立 `TERN_CONFIG_DIR` 和生产 `stage.environment/command` 的配置覆盖、阶段标记及 argv；模型由 `--model` 指定，提示词经 stdin 传入。只允许 `stage.native_lock` 识别的新式 `--no-tools`，保留 `--no-session --no-extensions --no-context-files --no-rules --no-skills` 等开关。不能证明工具锁时直接停止，不回退到业务 Workspace，也不加载旧版 guard。只使用 `omp` 已有的模型配置/凭证，不启动业务 Tern；不会访问飞书 API。每次模型调用最多 180 秒；进程/供应商失败保留实录并停止，**不作为模型内容错误计分**。

## 数据与标注

`cases/<id>.json` 与 `recordings/{perfect,flawed}/<id>.json` 分离；换模型只换返回值。每份录制按批次存储，内置和实录均须携带 `promptSha256` 和原始 `text`（无效 JSON 仍保留为文本）。实录另含 `cost`、`latencyMs`。缺记录、批次数或请求指纹不符时回放报错，不会尝试在线补跑。提示词或前序状态改变时应审阅新请求后重新录制，不能只替换哈希。所有运行产物归入 gitignored 的 `.local/`。

| 用例字段 | 含义与约束 |
| --- | --- |
| `id`, `description` | 文件名对应的稳定编号、中文场景说明；用合成角色/项目/单号，不使用真实姓名、open_id 或可访问的业务文档 token。 |
| `batches[].messages[]` | 有序到达；`chat_id/chat_name/chat_type`（`group` 或 `p2p`）、`sender.{id,name,sender_type}`、`create_time`、`message_id`、`content`，可加 `root_id/parent_id`、`deleted`。案例内 ID 唯一；回复链是一个路由单元。 |
| `seeds[]`（可选） | `key,id,title,category,messages`。金标逻辑键与生产稳定 ID 分开；初始证据也要标归属，但不算本轮新进展。 |
| `batches[].locks[]`（可选） | `cluster_id,topic_id`，可带 `correction_id` 和 `readonly_ids`。目标已存在；只读 ID 来自同线程较早已提交的证据，不属于该簇新消息。 |
| `gold.assignments` | 每条消息 ID → 逻辑议题键或 `noise`。同一不可拆回复链给同一键；独立流水与无事由的确认通常是 noise，但对具体事项的跟帖可以 attach + unchanged。 |
| `gold.topics[key]` | `category` 为六类之一，`milestones` 按转折给 `{summary,evidence:[消息ID,…]}`。列**必需**证据；不要把整个线程当证据。每个转折须能在单一调度簇内表达。 |
| `gold.negatives[]` | `{message_id}` 禁止该消息所在簇产生任何进展；`{message_id,forbid:"已重启"}` 只禁止摘要出现给定字面片段。负例不阻止有据的相反方向转折。 |

**加一个用例**：先只读合成对话，按“具体对象＋同一事件”定议题边界，再标每个读者需要更新认知的事实、必需证据和容易编造的结论。没有更改状态就不给转折。主动客户 POC/经营标 `customer`，客户报错标 `oncall`；内部自测/全站故障标 `issue`；改方向/拍板为 `decision`，既定事项发版为 `delivery`，非事务性方法/行业信息为 `intel`。跨群在不同批次并入时需有生产召回可见的明确实体；用 `reply` 只表达真正的回复关系。用另一个标注者审查消息和金标后，编写两套录制，运行 `replay --case <id>`；核对报告中真正出现的单元、候选约束、证据与最终状态。第一批新议题的稳定 ID 形如 `t1800000000-1`；同一批多个簇合并时用前面 create 的 `temp_id`。

## 指标口径

所有计算先按用例隔离 ID；总分**合并计数后再除**，不是逐例百分比的均值。高分不等于正确：同时看分母。空的正向质量比率按 1、空的错误率按 0 表示无反例；没有测量过的成本/耗时是 `null`（表中 `—`），不是零成本模型。

- **动作**：按实际调度顺序，已经出现过（含 seed）的金标议题需 attach，首次为 create，噪声为 noise；不随模型先前的错误改变期望。准确率 = 正确簇 / 全部簇。缺失、重复或被生产拒绝的单元不能靠猜中 action 得分。混淆矩阵行是真值、列是预测。噪声 P/R = 判对的 noise /（预测 noise 或金标 noise）。
- **锁定与原始进展判断**：每个有 `forced_target` 的簇检查原始返回是否唯一、是否 attach 到指定 `topic_id` 且没有 `temp_id`；本地即便帮模型纠正了目标，违规仍计入 `forcedTargetViolations`。另报 `progressAccuracy` 及进展混淆矩阵：本簇含金标转折所需的证据消息即为 milestone，否则为 unchanged。结构可读且唯一的原始路由按其判断计分，即使最终被生产校验拒绝；缺失、重复、解析失败或进展结构不可读均为 invalid。这与「用户最终看到的转折」是两种不同的评价。
- **聚类**：令 G、P 为不同消息 ID 的无序对集合，分别表示金标、最终预测中“属于同一非噪声议题”；不把所有 noise 当同一簇。`pairPrecision=|G∩P|/|P|`，`pairRecall=|G∩P|/|G|`，F1 为调和平均。跨会话召回只在 `chat_id` 不同的金标正对上计算。过拆 = 与多个预测议题相交的金标题数；过并 = 与多个金标议题相交的预测题数。单消息漏题不会产生正对，必须结合归属准确率和计数差读。
- **端到端对齐**：以成员消息 ID 交集大小为权，用最大权二分匹配将最终议题与金标一对一对齐；交集总量优先，并列优先更多正交集匹配，零交集不匹配。不匹配标题字符串，也不要求新建 ID 与人工键同名。归属准确率为对齐后归属正确（含正确 noise）的消息数 / 金标及预测 ID 并集大小；议题数差 = 最终数 − 金标数。差为零仍可能同时过拆和过并。
- **进展**：在对齐的同一议题上，以 `(chat_id,message_id)` 构成证据集；有交集才允许匹配。一次转折不能被重复领取：优先最大化一对一匹配数，再最大化证据交集总量，再偏好证据完全一致。进展 P/R = 命中数 /（全部最终预测转折或全部金标转折），包括未匹配议题的转折。另算证据 P/R = 已匹配转折证据交集总量 /（全部预测或金标证据集大小总和）；exact-rate = 证据集相等的匹配数 / 命中数。由此区分“猜中一次变化”和“引对全部证据”。
- **假进展、非法引用与断言**：假进展率 = 没有任何金标进展却被最终进展引用的新消息数 / 所有无金标进展的新消息数（不同 ID 去重，不含 seed）。原始证据有效率 = 位于本路由当前可见 `messages`、会话正确且未删除的引用次数 / 原始引用总次数；旧上下文、别簇或虚构 ID 即使已被生产拒绝也进入分母。负例对触发消息所在簇的原始路由检查，每条断言至多记一次违规。
- **分类**：比较一对一对齐后的最终分类，未匹配题和非法分类也进入混淆矩阵，不只在成功 create 的样本上算。准确率 = 正确分类数 / 比较数；每类 `F1=2TP/(2TP+FP+FN)`，宏平均等权平均六类中金标或预测出现的类别，额外的缺失/非法哨兵不是类别。
- **解析与提交**：解析失败率 = 不可解析的批次 / 调用批次；校验失败率 = 已解析批次中被拒或缺路由的单元 / 已解析批次单元数，避免对同一失败重复归因。live 记录 `turn_end.message.usage.cost.total` 报告的费用及每次 CLI 进程墙钟毫秒，回放实录显示原测量值，不重复计费。
- **单例通过**：不仅仅是相同题数；动作、消息归属、转折、一一匹配的完整证据集、分类均正确，且无解析、校验或负例错误。任意摘要同义改写不因文字不同扣分；无语义裁判。

## 如何读报告

先看 `report.md` 汇总和混淆矩阵，再按 `report.json` 中失败用例的 `matching`、`diagnostics`、`trace.turns`、`trace.topics` 回看。动作对而归属错，先查 attach 到的具体目标；进展召回对但证据 exact 低，先查是否多引/少引。`compare` 只接受同报告版本、同数据指纹；终端和 `delta.md` 只列变化指标，`delta.json` 有全部指标和逐例通过状态。差值一律为候选减基线：P/R/F1 越高越好，失败率/违规数越低越好，题数差应趋近零。成本、速度不能代替质量。
当汇总没有变化时，仍可比较 `delta.json` 各用例的 `changes`：一个群聊改善、另一个私聊退化可能在总分中抵消。

**局限**：小规模合成集验证可归因的回归，不推断线上分布或置信区间。议题粒度、客户/工单边界、分歧何时构成转折仍有标注主观性。证据重叠不证明句子蕴含；字面负例可能漏掉同义谎报，也可能误中否定句，应人工复核摘要。回放能测协议/应用变化，不能测模型对提示词的敏感性；live 单次差异也可能只是采样波动。这里不评价召回之前的飞书分页、人工纠正 UI、重试策略、展示、真实业务权限或模型供应商可用性。
