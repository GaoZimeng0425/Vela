# 会话核心重做成一条事件日志:只追加的日志是唯一的事实(照 DSH)

2026-12-18。起因:2026-12-17 修「以为没输入又发了一遍」(ADR-0024 4.7 第 8 条)时,改动接在了一套多处同步的机制上,只读评审抓到一个回退,修法又是加补丁;用户看过两边收件口的代码后说「代码和 DSH 差那么多」「现在代码实现的好差」,先选「照 DSH 重做收件口」,看过草稿后改成「我希望一比一复刻 dah 的代码实现,jsonl 唯一事实源」,范围选整个会话核心。三路只读提取(DSH 的会话与持久化、DSH 的循环与收件口、Vela 现状)之后,逐项对照表于 2026-12-18 交用户过目,用户回「开始」;同日定了旧记录升级时一次转完、分叉会话与投影缓存都带、文件名 `session-event-log`、新模块 `SessionCore`、地基先做而切换等另两支循环分支合并。

DSH 指本机克隆 `deepseek-harness`(HEAD 841f76d3c5)。下文 DSH 的路径都相对它的 `packages/`,Vela 的路径相对仓库根。

## 1. 决策(用户拍板,2026-12-17 至 12-18)

1. **一条只追加的事件日志是唯一的事实。** 内存里那条日志是运行时唯一的事实:循环和各部件只做一件事——往它追加事件;收件口、给模型的历史、消息列表都是它的投影;JSONL 是它的持久化;重启读回同一条日志。范围是整个会话核心,照 DSH 一比一。
2. **一比一指的是设计、事件词表、规矩**,跨语言做不到代码一比一。每条规矩都注 DSH 的出处;对不上的只有 Vela 自有的产品功能与旧记录的转换(第 5.3、6 节)。
3. **旧记录升级时一次转完**:新版第一次启动把现有会话文件全部转成新格式,之后只留一套读法(没选「用到再转」和「不转」)。
4. **DSH 有而 Vela 没有的两件都带**:分叉会话、投影缓存。
5. **名字**:决策记录 `0033-session-event-log`;新模块 `SessionCore`(只依赖 Foundation,在 `AgentCore` 下面);日志本身的类型 `SessionLog`。
6. **实施**:由 ZCode 做。地基先写——只写新模块,全是新文件,不改现有行为;切换(替换账、记录行、运行器里的表)原本要等另两个会话在途的 `feature/loop-batch-core`、`feature/loop-wiring` 合并进 develop,两支在写这份记录时已经合并(`cb73307`、`ee503cc`),分支从合并后的 develop 切出,地基做完直接接着切换。
7. **沿用 2026-12-17 定的**:事件(任务结果、Webhook、定时)的行收下就出;干活 Agent 一起改成同一种做法;收件口的名字沿用 `AgentInbox`。

## 2. 现状(本次核实的)

Vela 把同一场对话记了四遍,各有各的读法:

- **账**(`Sources/AgentCore/Conversation.swift`):给模型看的历史,带序号只追加,注释里写着「是 Agent 的唯一事实来源」;条目有四种(用户话语、观察、模型回复、工具结果)加压缩三条与请求配置,模型视图由折叠替换算出。收件口、轮与步的开合、门控都不在账里。
- **播报**(`Sources/AgentCore/LoopEvents.swift`):循环每一步在做什么,14 个点加 8 种播报,只发给接的人,不落盘(ADR-0028)。
- **记录行**(`Sources/Session/JournalEntry.swift`):落盘的 16 种行,靠中转把播报翻译成行;每行排一个串行任务追加写,不 fsync,写失败丢这一行(ADR-0020 第 6 条)。其中 `rewrite` 行在产品代码里没有写入方。
- **只在内存里的状态**:主 Agent 运行器 6 张关于输入的表(`Sources/Session/MainAgentRunner.swift:146-164`),消息列表 2 张对照表加每行上的标记(11 个入口改),收件口两格,干活 Agent 3 处(排队时附的捎话、收尾期扣住的、是谁点的停止)。

文件:主 Agent 每次运行开一个新文件,压缩成功再开一个,一本账是一串文件,靠 `continuation` 行接起来(`Sources/Session/MainAgentRunner+LongSession.swift:78-88`、`Sources/Session/AgentRecorder.swift:137` 与 `157`)。

读:13 处各自解析文件(有的互为上下级)——`loadMainLedger`(含 `loadChain`)、`newestAgentSegment`、`neededFloor`、`parse`、`rebuild`、`restoreLedger`、`protectedAgentSegments`、`ledgerBooks`、`resumableBook`、`restoreResumed`、`taskRunStepResult`、`archiveSources`、`searchLedgers`。

本机 2026-12-18 的数据:106 个文件、1844 行,都在 30 天保留期内。`item` 1246、`gate` 155、`session-start` 106、`request` 104、`session-end` 102、`inbox-note` 65、`continuation` 62、`ledger-restart` 3、`ledger-resume` 1;听写的三种行 0。

## 3. DSH 的会话核心(本次核实的)

### 3.1 信封与文件

- 每条事件 `{type, seq, time, data, ignorable?, surfaceOp?, sourceEventSeqs?}`:`seq` 等于日志长度(连续性契约,`core/session/src/index.ts:490-492`);`time` 是追加那一刻的 Unix 毫秒(`index.ts:289-292`);`data` 必须能无损转 JSON,不行当场拒;读者遇到不认识又没标 `ignorable` 的类型必须拒绝重建(`docs/subsystems/session.zh.md:273-283`)。
- 文件首行是会话头(`type: 'session'`,版本、id、创建时刻、父会话、来源、委托深度等),之后每事件一行(`session/session-persistence-jsonl/src/format.ts:84-99`)。压缩可配 `zstd` 或 `none`,文件名分别是 `.jsonl.zstd` 与 `.jsonl`(`format.ts:36-48`)。

### 3.2 词表

| 事件 | 进模型历史 | 记什么 |
|---|---|---|
| `session/end-seed` | 否 | 分叉与恢复历史的分隔标记,只有日志构造与分叉能写 |
| `turn/start`、`turn/end` | 否 | 轮的开合;收尾原因七种:完成、中止(带原因)、被拦、出错(带结构化错误)、到输出上限、被打断(只有崩溃恢复写)、分叉(只有分叉写) |
| `step/start`、`step/end` | 否 | 步的开合,一步是一次模型调用加它要的工具执行 |
| `user/message` | 是 | 带来源的用户角色消息:人的话、注入的上下文、目标续轮 |
| `system/message` | 是(空内容不产消息) | 系统提示词;首条占第 0 位,之后只能整条替换 |
| `developer/message` | 是(空内容不产消息) | 每步的开发者指令,指向一条更早的 `request/header` |
| `assistant/message` | 是(空内容跳过) | 带逐字流、用量、是否被打断;没有单独的用量记录 |
| `assistant/attempt` | 否 | 没产出可见内容的模型尝试(失败、重试、取消、流出错) |
| `tool/call` | 否(调用在助手消息里) | 参数存模型原样的字符串 |
| `tool/result` | 是 | 给模型的结果、内部错误、工具自己的展示数据 |
| `request/header`、`request/context` | 否 | 请求头与路由;增量归并出最新快照 |
| `agent/inbox/spliced` | 否 | 收件口的一次改动:`{target, start, removedCount?, inserted, outcome?: 'canceled'}` |
| `compaction/start`、`compaction/summary`、`compaction/end` | 否 | 压缩的锁、摘要记录、解锁(带失败原因) |
| `hook/invoked`、`hook/result` | 否 | 只给外接命令式钩子写;原生插件的拦截点不写记录(`experimental/hook-protocol/src/types.ts:19-45`) |

一轮里的顺序:轮开 → 系统提示词与用户消息 → 步开 → 请求头 → 回复或失败尝试 → 工具调用与结果 → 收件口事件 → 步关 → 轮关。没有步的轮合法(被拦、空输入、取消、失败)。

### 3.3 surface 与派生历史

- surface 是「产生消息的五种事件」的节点序:追加进尾;替换按 surface 顺序定位一个闭区间,两端必须都是当前节点、都早于新事件,新节点原位插入(`core/session/src/surface.ts:320-374`)。
- `sourceEventSeqs` 必须完整、唯一、非空、都早于当前事件,替换时必须覆盖全部被遮蔽节点;`assistant/message` 禁止携带。
- `deriveMessages()` 按 `contentGeneration` 增量缓存(`core/session/src/index.ts:778-799`)。另有「消息投影」(如图片省略)只改写已记录消息的内容,不改节点成员。
- 压缩的摘要本身放在一条带替换标记的 `user/message` 上;三种压缩事件只进日志。锁括住整个操作:先 `compaction/start`,再摘要与替换,最后 `compaction/end`;压到一半崩溃留下「有 start 没 end」,能被认出来,崩溃修复不碰压缩(`docs/subsystems/compaction.zh.md:9-25`)。

### 3.4 投影

- 每个投影是一对纯函数:`init`(空日志的初态)加 `apply`(上一状态加一条事件得下一状态);不关心的事件必须返回同一个引用,同引用等于零下游工作(`session/session-projection/src/index.ts:84-103`)。
- 登记处订阅每条提交的事件,立刻折全部投影;晚注册的从头折整段日志;`snapshot` 只算被选的投影;冷读(没有运行中的 Agent)用同一对函数折文件尾部。
- 投影缓存把折好的状态落盘,行是 `(会话 id, 投影名, 版本, 序号, 值)`;节流写 behind 加三个强制点:建会话、`turn/end`、处置(`session/session-projection-cache/src/index.ts:73-100`)。

### 3.5 持久化

- 契约:`create`、`open(id, access)`、`flush`、`stat`、`list`;句柄 `read`、`append`、`flush`、`close`。写句柄原子认领单写者,已有活跃持有者报 `SessionAlreadyOwnedError`(`session/session-persistence/src/errors.ts:31`);读句柄不取所有权。`read` 绝不返回撕裂的尾巴;`append` 尽力而为,只有 `flush` 应答的才承诺崩溃后还在。
- 写 behind:首条待写事件起固定 200 毫秒窗口(`session/session-persistence-jsonl/src/storage.ts:37`),到期一批写入并 fsync,部分写失败先回滚截断再抛(`session/session-persistence-jsonl/src/index.ts:1524-1557`)。后台写失败时事件按序保留、自动路径暂停,下次显式 `flush` 重试并响亮拒绝。
- 检查点策略(`session/session-checkpoint-policy/src/index.ts`):模型请求发给适配器之前排空;顶层工具执行之前排空;下一次请求边界把上一步那批落盘。排不出去就不往下走。循环在轮次边界不等落盘。
- 崩溃恢复:截掉撕裂的尾巴;轮次中途崩溃留下的开放轮由 `interruptedTurnClosers` 补出缺失的工具错误结果(没开始、结果未知两种)、`step/end`、`turn/end{interrupted}`,作为普通一批经同一句柄追加,时间戳沿用最后一个真实事件(`core/session/src/repair.ts:29-98`);之后收件口做 `restoreInterrupted()`(`core/agent-loop/src/index.ts:631、772-820`)。修复只在写所有权之下发生。

### 3.6 收件口

收件口本身就是一个投影(`core/agent-loop/src/inbox.ts` 的 `inboxProjectionDefinition`):状态是两格队列(`next-turn`、`next-step`)加两份名单(`pending`:读走了、这一步还没开;`interrupted`:被打断的轮留下的)。规矩逐条:

- `agent/inbox/spliced`:先校验位置与条数,再改队列。只移除、没带 `outcome` 的是「读走」,移除的进 `pending`;带 `outcome: 'canceled'` 的是作废,把这些 id 从两份名单里去掉(同一条又插回来的除外)。两条队列里出现重复 id 抛错。
- `step/start`:清空 `pending`(读走算结算了)。
- `turn/end`:清空 `pending`;原因是 `interrupted` 时把它转成 `interrupted`,否则也清空。
- `session/end-seed{inherited: true}`:两份名单都清空(分叉继承父会话的队列,不继承它没开步的读走)。

对外的收件口是命令外壳:每次改动都是往日志追加一条事件,再发实时的插入、读走、作废通知(这些是 Agent 内的通知,不进日志)。`claim` 取走全部 `next-step` 加 `next-turn` 队首一条;`returnClaims` 在这一步开始前轮就结束时把读走的放回 `next-turn` 队首,除非 `clear()` 作废过;`restoreInterrupted` 把被打断的轮留下的放回队首;`clear()` 先清 `next-step` 再清 `next-turn`,各记一条作废事件。

### 3.7 分叉与子代理

- 分叉取含边界事件的前缀,给开着的轮补收尾(原因 `forked`),继承的事件数记在会话头旁、不进日志。
- 子代理是一场独立的会话,会话头带父会话、来源、委托深度;父会话上有一个投影列出全部子代理。

## 4. 对照表(2026-12-18 用户过目)

### 4.1 总纲

| 件 | Vela 现在 | 复刻后 |
|---|---|---|
| 唯一的事实 | 只有账;收件口、轮与步、门控在账外 | 同 DSH:一条事件日志 |
| JSONL 的角色 | 账的写盘副本加旁注行 | 那条日志的持久化 |
| 谁写 | 账由循环追加,记录行由中转翻译 | 所有部件调同一个 `append` |
| 谁读 | 13 处各自解析 | 一个读入口加各处投影 |
| 落盘 | 串行追加,不 fsync,失败丢行 | 写 behind 200 毫秒一批加 fsync,三个检查点 |
| 崩溃后 | 内存里给悬空调用补「已取消」,不写回 | 截撕裂尾,补收尾事件写回 |

### 4.2 事件逐项

| DSH 事件 | Vela 现在 | 差别 |
|---|---|---|
| 文件首行的会话头 | 首行 `session-start` | 位置相同,字段换成会话头 |
| `turn/start`、`turn/end` | 没有轮的开合,每次运行一条 `session-end` | 新增;「步数用尽」DSH 没有,走它留的扩展口加一种 |
| `step/start`、`step/end` | 没有 | 新增 |
| `user/message` | 账条目、`item` 行、`inbox-note` 行 | 收下那一下改成收件口事件;进模型历史是带来源的一条 |
| `system/message` | 请求配置记录 | 拆成事件;变了是替换第 0 条 |
| `developer/message` | 没有这个角色,挂钩加的话记成用户条目 | 新增 |
| `assistant/message` | 账条目带用量、是否被打断;逐字流不存 | 字段对上,逐字流新增 |
| `assistant/attempt` | 不记 | 新增 |
| `tool/call` | 在回复条目的 `calls` 里,结构化完整参数 | 拆成独立事件,参数存原文 |
| `tool/result` | 账条目,截图另存文件 | 对上 |
| `request/header`、`request/context` | 请求配置记录加 `request` 行 | 对上,拆成两种 |
| `agent/inbox/spliced`、`agent/inbox/discarded` | `inbox-note`、`inbox-discard` 行加内存两格 | 每次变化一条事件 |
| `compaction/*` | 账里三条加替换标记,每压缩一次换文件 | 事件留在同一个文件 |
| `session/end-seed` | `continuation` 行 | 只在分叉和恢复时出现 |
| 不认识的类型 | 跳过这一行 | 不带可忽略标记的,拒绝重建 |

### 4.3 Vela 有、DSH 没有的记录

门控裁决、听写(终稿、输入方式)、任务(任务号、档案、触发序号)、观察与工具的计时。`rewrite` 行没有写入方,不搬。

### 4.4 只在内存里的状态

| 现在只在内存里 | 复刻后 |
|---|---|
| 运行器:进过格没开轮的、收下了还没轮到的、本进程收过的输入 id | 收件口投影 |
| 运行器:这一轮开头的、读进账的、当前是哪条 | 从轮开到步开之间的事件折出 |
| 运行器:是否在回应用户、要不要念 | 折出来 |
| 运行器:占位标记(重新开始中、压缩中、切回中、运行链队尾)、浮窗草稿 | 运行时的调度与界面状态,不进日志 |
| 收件口:两格、开没开 | 投影 |
| 消息列表:两张对照表、每行标记 | 折出来;`isRunning`、草稿位置是界面状态 |
| 干活 Agent:排队时附的捎话、收尾期扣住的、是谁点的停止 | 每件任务一个收件口投影,任务排上队就建 |
| 记录器里的计时字段 | 事件上的 `time` 与逐字流 |

右栏是分配方案,DSH 没有这些概念,切换时逐个定。

## 5. 落到 Vela(按默认处理,用户看过要点)

### 5.1 模块与分层

- 新模块 `SessionCore`,只依赖 Foundation,在 `AgentCore` 下面。四块都在它里面:日志本体(信封、词表、消息模型、会话头、`SessionLog`、surface、派生历史、补收尾、分叉)、投影(定义、登记处、冷读、收件口投影)、持久化(契约、JSONL 后端、检查点策略)、投影缓存与旧记录转换器。
- `AgentCore` 依赖 `SessionCore`:切换后循环的每个记录点换成 `append`,账与折叠退役。
- `Session` 模块切换后只剩运行与界面:运行器、消息列表、各处投影。

### 5.2 信封在 Swift 里的形状

- DSH 的类型表是开放的(各包用声明合并往里加)。Vela 的产出方都在同一个构建里,收成枚举,每种事件一个 case。读文件的规矩不变:认识的类型解出来;不认识但标了可忽略的留一个占位(保 `seq` 连续);不认识又没标可忽略,拒绝重建。
- 开放的口子对应 DSH 的 `appendPluginRecord`:另有一个 `plugin` 分支,类型名自定、载荷是一个 JSON 值、一律可忽略。Vela 自有的事件以后都走这个口子,`SessionCore` 里不出现 Vela 自有的事件;读文件遇到不认识但可忽略的类型也解成它。
- `hook/invoked`、`hook/result` 两种不搬:DSH 只给外接命令式钩子写,Vela 没有。
- `JSONValue` 先从 `AgentCore` 原样复制一份进 `SessionCore`,切换时 `AgentCore` 那份改成别名。
- `SessionLog`(对应 DSH 的 `Session`):`append` 是同步的——校验、给号、记时刻、入日志、按注册先后通知观察者;返回时各投影都已折过这一条。一条日志同一时刻只有一个持有者写;Swift 里用一把锁保证并发追加串行,通知期间持锁,观察者只拿到事件本身,不在回调里再读日志、不阻塞。
- 追加入参校验照搬:数据必须能无损转 JSON;`seq` 连续;surface 的每条合同;目录外的类型拒绝。
- 会话头的字段与 DSH 相同,`version` 取 1(Vela 自己的第一版格式,不用 DSH 的 4);另加一个可选的 `vela` 对象放一场会话的自有属性(种类、模型、前台应用、任务号、档案、触发序号、根序号)。这是核心类型里唯一的 Vela 字段,因为会话头的校验在 `SessionCore` 里。
- 消息模型(用户消息、助手消息及其内容块、工具结果消息)搬进 `SessionCore`。`AgentCore` 里现有的 `AssistantMessage`、`ToolCall`、`ToolResult`、`Observation` 切换时改成别名或映射。

### 5.3 Vela 自有的东西走 DSH 给插件留的路

- 自有记录各是一种事件,进同一条日志,类型名以 `vela/` 开头,带可忽略标记:门控裁决、听写终稿、输入方式。核心事件的字段与 DSH 相同,不往里加 Vela 字段;观察采集、工具执行(扣除等放行)这些计时分属各自的自有事件。
- 任务的字段(任务号、档案、触发序号、根序号)放在干活 Agent 那场会话的会话头里,与 DSH 的父会话、来源、委托深度并列。
- 循环的钩子是原生闭包,对应 DSH 不写记录的那一类。条目上记下的钩子名字放哪(进 `source` 还是另记一条自有事件),切换时定,不往核心事件里加字段。

### 5.4 文件

- 不压缩,取 DSH 自己「不压」那一档。
- 会话 id 沿用现在的 `yyyyMMdd-HHmmss-6 位十六进制`,按文件名排序即时间序。
- **一场会话一个文件**:主 Agent 不再每次运行、每次压缩开新文件;`continuation`、`ledger-restart`、`ledger-resume` 行与「段」「本」的说法消失。
- `/new` 是新建一场会话;`/resume` 是打开旧的一场继续追加。
- 保留期不变(30 天,录音 7 天),按文件修改时间算;最新一场与被切回的那一场不删。

### 5.5 术语(改 `CONTEXT.md` 时用)

- **会话日志**:从「账」扩成整条事件日志(类型 `SessionLog`)。
- **会话事件**:日志里的一条(`SessionEvent`)。「事件」「事件日志」仍归 EventHub;ADR-0028 的「事件实例」仍指循环的钩子登记处。
- **会话记录**:落盘的 JSONL 文件,不变。
- **投影**:从日志折出来的状态(收件口、模型历史、消息列表)。
- 退役:账、总账、旁注、段、本。
- 收件口:名字沿用 `AgentInbox`,做 DSH 那样的命令外壳;「变化」不再单独起名,就是 `agent/inbox/spliced`,载荷类型照 DSH 叫 `InboxSplice`。

### 5.6 行为不变清单(切换时逐条对照)

- 收下即上屏(标待处理)、开轮去标记、插队被读走去标记、作废标未处理、开轮前被停止出已打断、`/new` 与 `/resume` 之后那一行补回。
- 事件(任务结果、Webhook、定时)的行收下就出。
- 任务的捎话:排队时附的开工后读到;运行中捎的下一步读到;任务结束后捎的发没送到;结果事件与收尾行里读到几条、没读几条。
- 压缩:锁、摘要替换、视图下界。
- 翻记录、任务卡读某一步的工具结果、保留期。
- 重启后没读的输入:见第 9 节第 1 条(待用户定)。

## 6. 旧记录转换(用户选:升级时一次转完)

新版第一次启动、打开任何会话之前做:

1. 扫 `~/.vela/sessions/`:首行不是会话头的都是旧文件。
2. 按接续链与重新开始、切回的指认把旧文件归成一本本的账;每本转成一场会话、一个文件,会话 id 用这本账最新一段的 id。
3. 每次运行转成一轮:`turn/start` 到 `turn/end`;同一次运行里的压缩段并进同一轮。每次请求到它的工具结果转成一步。
4. 先写新文件,读回核对:事件序号连续,派生出的模型历史与旧账的模型视图逐条相等。通过才动旧文件;不过的原样留着、不删,在对话窗口里报一行。

转不准的地方:

- 步与轮的开合旧记录没有,只能按行序推断。
- 失败的模型尝试、逐字流旧记录没有,只能留空。
- 工具参数旧的存结构化完整参数,转成字符串不丢内容,空白与模型原文可能不同。
- 重启时没读的用户的话(旁注有、条目没有):按第 9 节第 1 条的结论转成留在收件口或作废。

转换器用一次,下一版删除。

## 7. 对既有决策的修订

- **ADR-0020(会话记录)**:第 1 条(行格式)、第 2 条(原样记录)、第 3 条(会话延续)、第 6 条(写入尽力而为)重写;第 4 条保留期、第 5 条根目录不变。
- **ADR-0024**:4.4 第 9 条(重启后没读的标未处理)、4.7 第 2 与第 8 条(收下即上屏)、4.8(账)、4.6 第 8 条(任务卡读某一步)、4.9 记笔记时核对的账序号。行为见第 5.6 节,机制改成从事件折。
- **ADR-0026**:每步用量改从 `assistant/message.usage` 读。
- **ADR-0028**:「落盘要先于界面」靠注册顺序那一段重写。
- **ADR-0032**:账段保护改成按会话。
- **`CONTEXT.md`**:第 5.5 节的词条。

## 8. 分步与验收

编码期间只跑本步自己的测试(`swift test --filter SessionCoreTests/…`);每一步做完交一个只读评审,结论记在第 10 节。

**地基(现在做,`SessionCore`,全是新文件)**

1. **日志本体**:信封、词表、消息模型、会话头、`SessionLog`(追加与校验、读、surface、派生历史、分叉取前缀)、补收尾。对照 `core/session/src/{index,surface,types,repair}.ts`。验收:给号连续、时刻、不可序列化拒绝、surface 合同逐条、空内容的助手消息不进历史、替换后原位插入、崩溃日志补出工具错误结果与两道关、七种收尾原因。
2. **投影**:定义、登记处(每条提交后立刻折、晚注册从头折、`snapshot`、变更通知)、冷读、收件口投影。对照 `session/session-projection/src/index.ts`、`core/agent-loop/src/inbox.ts`。验收:同引用零工作、第 3.6 节四条规矩逐条、冷读与热折结果相同。
3. **持久化**:契约、JSONL 后端(首行会话头、不压缩、写 behind 200 毫秒一批加 fsync、撕裂尾截断、原子发布、读不返回撕裂尾、单写者)、检查点策略。对照 `session/session-persistence*`、`session/session-checkpoint-policy`。验收:崩溃后读回的日志等于内存里确认过的、第二写者被拒、三个检查点位置。
4. **投影缓存与转换器**。验收:缓存命中与从头折结果相同;本机 106 个文件转完核对通过。

**切换(`feature/loop-batch-core`、`feature/loop-wiring` 已合并,不必再等)**

5. 循环改写事件;账与折叠退役;挂钩的 14 个点不动。
6. 收件口改成命令外壳加投影;运行器的表、干活 Agent 的三处删掉。
7. 消息列表改成投影;对照第 5.6 节逐条。
8. 重启与各功能改读日志与投影缓存;首次启动转换;13 处解析与中转删除。
9. 文档:第 7 节的修订。

## 9. 没定的

1. **重启后没读的输入**。DSH:没收下的留在收件口,Agent 下次运行接着处理;被读走没结算的放回队首。Vela 现在(ADR-0024 4.4 第 9 条):标「未处理」,不再处理。照 DSH 就要改这条决策;保持现状就是在重启恢复时清格(记作废事件)而不是放回队首。
2. 循环两批(并发调用、重试与收尾的接线)已合并,它们新加的记录字段(逐调用计时等)怎么进事件,切换时定。
3. DSH 的子代理在创建时是否继承父会话的历史,没读到创建处。
4. 切换后干活 Agent 的收件口投影里,任务结束后才到的捎话怎么表示(DSH 没有这个状态)。

## 10. 实施记录

- 2026-12-18:分支 `feature/session-event-log` 从 develop `529cc2a` 切出(循环两批已并入),本记录随分支提交;开始第 8 节地基第 1 步。

## Consequences

- 四套词表收成一套;状态只记一处,界面与收件口从同一条日志折出,不再有对照表和散着的改标记入口。
- 13 处各自解析文件的代码与「段」「本」的簿记消失;压缩不换文件。
- 带来 Vela 以前没有的:严格的追加校验、单写者、fsync 与检查点、失败尝试与逐字流的记录、分叉会话、投影缓存。
- 代价:动约 60 个文件,按天计;修订五份决策记录与一批词条;旧记录的转换有四处转不准;切换要等另两支循环分支合并。
- 昨天加在记录行上的写入计时随旧行格式一起退役;事件上的 `time` 就是提交时刻,开轮慢的问题以后看它。
