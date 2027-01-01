# Vela 架构总览

> 2026-11-17 整理；2026-12-13 按 ADR-0023 与 ADR-0024 已落地的部分（事件日志库、路由表、任务看板、总账、插队与排队、瘦身）同步；2026-12-16 补上第 6–8 步落地后的说法（Memory 模块、生产路由表、排队格的写入方）并订正第五节；2026-12-17 按循环的钩子落地的情况（ADR-0028 第 8 节第 1 步）补上第三节、第四节速查与第五节;同日补上 MCP 客户端(ADR-0018)与用户 agent 配置、skill 引用(ADR-0016)落地后的说法;2026-12-18 按 ADR-0026 各批次落地的情况同步(用量读记与显示、出错重试、输出被截断、被打断入账、一步多调用、空转识别三路信号、收尾一问);2026-12-19 补上入口配置的保存与「Webhook 与定时」设置页(ADR-0035),按 MCP 的钩子落地的情况(ADR-0028 第 12 节)同步第四节的速查与第五节,并订正速查里「用户 agent 配置」「skill」两行(运行中 /reload 重新读、主 Agent 也用 skill);同日主 Agent 与干活 Agent 同一种配置落地(ADR-0037),改第三节第一条与速查「门控」「用户 agent 配置」「skill」「MCP」四行与第五节。依据 `Package.swift`、`Sources/` 实际代码与 `docs/adr/` 决策记录；结构变动时同步本文。
>
> 2026-12-18 按会话核心切换(ADR-0033)落地后的样子同步:新增 `SessionCore`,账换成只追加的事件日志,收件口与消息列表是它的投影。
>
> 相关文档：领域词汇 `CONTEXT.md`；架构决策 `docs/adr/0001–0037`；开发与合并流程 `docs/agents/develop-flow.md`；没定案的想法 `docs/ideas/`。

## 一句话

单个菜单栏进程（ADR-0002），代码按「能力适配器」拆成 **21 个库 + 1 个可执行**（ADR-0001 / ADR-0022）：**组装根 → 会话编排层 → 能力模块 → 内核**，依赖单向；产品路径上只有 `AppEnvironment` 认识具体实现，只有 `AgentLoop` 跑决策循环，只有 `SessionCoordinator` 管并发。

## 一、模块分层与依赖

```mermaid
flowchart TD
    subgraph ROOT["组装根：唯一认识具体实现的地方（ADR-0001）"]
        VELA["Vela 可执行<br/>AppEnvironment · main · AppMenu<br/>设置窗口 · 对话窗口"]
    end

    subgraph ORCH["编排层（Session）"]
        SESSION["SessionCoordinator<br/>同一时刻一个会话，新按下 = 打断"]
        DICT["DictationFlow<br/>听写：实时上屏 + 终稿"]
        AGENT["UtteranceCapture<br/>Agent 热键收音 → 一句话事件<br/>主 Agent / 干活 Agent 运行器 · 会话核心的接线(AgentSessions) · 消息列表 · 指点"]
        SESSION --> DICT
        SESSION --> AGENT
    end

    subgraph CORE["内核：纯 Swift，无 AppKit"]
        SESSIONCORE["SessionCore<br/>SessionLog 会话日志 · SessionEvent · AgentInbox 收件口<br/>投影与登记处 · JSONL 持久化"]
        AGENTCORE["AgentCore<br/>AgentLoop · LoopEvents · Gate<br/>LanguageModel · ToolSpec / ToolResult · 瘦身 · 请求装配"]
        EVENTCORE["EventCore<br/>EventHub · EventStore（SQLite）· 路由表 · HandToken<br/>（生产接任务看板、主 Agent、各干活 Agent）"]
        TASKBOARD["TaskBoard<br/>TaskLedger 任务看板<br/>状态由事件重放算出"]
        MEMORY["Memory<br/>主 Agent 的记忆<br/>~/.vela/memory 下的 Markdown"]
    end

    subgraph CAP["能力适配器：换实现只动这里 + 组装根一行"]
        ASR["Transcriber → AudioIn<br/>本地混合 ASR"]
        TTS["Speaker<br/>AVSpeechSynthesizer"]
        HOTKEY["HotkeyCenter<br/>KeyboardShortcuts 外部包"]
        STATUS["StatusSurface<br/>单窗多态状态浮窗"]
        PERM["Permissions<br/>TCC 检测与引导"]
        STATS["UsageStats<br/>JSON 用量统计"]
        PROVIDER["Provider<br/>OpenAI 兼容 SSE 客户端<br/>大脑 + 视觉两个实例"]
        COMMON["CommonTools<br/>9 个动作工具 + wait_script + stop_script + find_control + look<br/>ToolRegistry"]
        CUA["ComputerUse<br/>CGEvent 合成<br/>Injection 文本注入"]
        SCREEN["ScreenContext<br/>AX 快照 / ref 表<br/>截图 / 点位解析"]
        BRIDGE["ShortcutsBridge → ProcessRunner<br/>有界子进程运行"]
        MCPB["MCPServer<br/>MCP 客户端:自管 server 进程 + 官方 SDK"]
        WEB["WebAccess<br/>搜索与读网页:五家服务各一个适配器"]
    end

    subgraph REMOTE["对外服务(ADR-0036):自带网络地基,不依赖任何 Vela 模块"]
        RB["RemoteBridge<br/>手机遥控的 Mac 端:gRPC 服务端 · 鉴权与准入 · 默认不监听"]
        RBPROTO["RemoteBridgeProto<br/>proto/ 生成的契约代码"]
        RB --> RBPROTO
    end

    VELA --> SESSION
    VELA --> AGENTCORE
    VELA --> EVENTCORE
    VELA --> TASKBOARD
    VELA --> MEMORY
    VELA --> ASR
    VELA --> TTS
    VELA --> HOTKEY
    VELA --> STATUS
    VELA --> PERM
    VELA --> STATS
    VELA --> PROVIDER
    VELA --> COMMON
    VELA --> CUA
    VELA --> SCREEN
    VELA --> BRIDGE
    VELA --> MCPB
    VELA --> RB

    SESSION --> ASR
    SESSION --> CUA
    SESSION --> SCREEN
    SESSION --> STATUS
    SESSION --> TTS
    SESSION --> STATS
    SESSION --> AGENTCORE
    SESSION --> SESSIONCORE
    AGENTCORE --> SESSIONCORE

    PROVIDER -.->|实现 LanguageModel| AGENTCORE
    COMMON -.->|实现 ToolExecuting| AGENTCORE
    MCPB -.->|实现 ToolExecuting| AGENTCORE
    CUA -.->|实现 EventSynthesizing / TextTyping| AGENTCORE
    SCREEN -.->|实现 ElementResolving / Sensing| AGENTCORE
    COMMON --> CUA
    COMMON --> SCREEN
    COMMON --> BRIDGE
```

读图的三个要点：

- **`SessionCore` 是零依赖的叶子**(ADR-0033):会话日志 `SessionLog`(只追加的事件是唯一的事实)、收件口 `AgentInbox`(插队格 / 排队格)、投影与登记处、JSONL 持久化。`AgentCore` 只依赖它,全仓共享类型在这里:`AgentLoop`(唯一循环)、`LoopEvents`(循环的事件实例与 22 个事件,ADR-0028)、`ToolResultSlimming`（工具结果瘦身）、`LanguageModel`（模型中立协议）、`ToolCall / ToolResult / ToolSpec`、门控 `Gate`。`Provider`、`CommonTools`、`ComputerUse`、`ScreenContext` 都只是实现它的协议，彼此不互相 import。
- **`Session` 是唯一同时认识能力模块的编排层**：`MainAgentRunner`(主 Agent,全机一场长期对话;默认只派活、转述)与 `WorkerAgentRunner`(干活 Agent,一次性运行,执行类工具默认只在它手里)是同一种引擎,各吃一份 `AgentProfile`、走同形的执行器链(ADR-0024 4.1、ADR-0037);任务池只认协议 `WorkerRunning`,另一种实现 `ExternalAgentRunner` 经 `ACPClient`(Agent Client Protocol 的客户端,只依赖 `ProcessRunner` 与 `SessionCore`)指挥 opencode、Claude Code(ADR-0072),把模型、工具、传感器、面板、门控都当协议吃进来；具体实现仍由 `AppEnvironment` 注入(两类 Agent 的接线在 `AgentAssembly`)。
- **`EventCore` 与 `TaskBoard` 都在叶子**：`EventCore` 有 hub、SQLite 日志库（经 GRDB）、路由表与节点协议（ADR-0023 已落地），生产默认路由表里有任务看板、主 Agent、各干活 Agent 三类节点,语音、打字两个入口发 `input.*` 事件进主 Agent(ADR-0024 第 6 步)。`TaskBoard` 只依赖 Foundation、不认识 `EventCore`，它的节点适配器 `TaskBoardNode` 在组装根。`Memory` 同样是只依赖 Foundation 的叶子(任务档案、检查点存档、笔记),写入由组装根接线(ADR-0024 4.9)。
- **`MCPServer` 是唯一带外部地基的新模块**(自带进程与官方 SDK,ADR-0022 第 1 条点名):只依赖 `AgentCore`,连本地或远程的 MCP server、把它们提供的工具变成一份 `ToolExecuting`。`Session` 与 `AgentCore` 不认识它:客户端的工具与内建工具注册表在组装根合成一份目录,门控按工具名前缀 `mcp__` 认出 MCP 工具(ADR-0018)。
- **`RemoteBridge` 是唯一从网络进来的入口**(ADR-0036):自带 gRPC 服务端,只依赖生成代码 `RemoteBridgeProto` 与 grpc / NIO 外部包,一个 Vela 模块都不认识;组装根只认它对外的 `RemoteServing`,设置窗口的「手机」页经 `PhoneSettingsModel` 控制它。默认不监听,现在只注册了版本服务。
- **`android/` 是同仓的另一端**(ADR-0036):Kotlin + Compose,包 `com.gaozimeng.vela.android`,不认识 Mac 这边任何一个 Swift 模块,两端只经 `proto/` 的契约往来(Android 构建时由 gradle 插件生成)。`data/` 是配对、配对码与它的存储;`net/` 是到 Mac 的 gRPC 连接;`ui/` 是开始、扫码配对、连接状态三个页面,主题包在生成的 `DesignTokens.kt` 外面(令牌与 Mac 那份出自同一份 `DESIGN.md`)。现在只会对版本(第 3 步)。

### 模块清单

| 模块 | 职责 | 内部依赖 | 关键实现 |
|---|---|---|---|
| `Vela`（可执行） | 组装根、菜单栏、设置(含「手机」页)、对话窗口、指点工具栏与覆盖窗、`--selftest`、事件节点适配器与默认路由表 | 22 个库（`ProcessRunner` 经 ShortcutsBridge / CommonTools 传递） | `AppEnvironment`、`main.swift` |
| `Session` | 会话编排、会话记录、指点、对话消息流 | Transcriber / ComputerUse / StatusSurface / Speaker / UsageStats / ScreenContext / AgentCore | `SessionCoordinator`、`MainAgentRunner`、`WorkerAgentRunner`、`UtteranceCapture`、`PointingLoader`、`DictationFlow`、`AgentSessions`、`SessionReads`、`ChatFeed` |
| `SessionCore` | 会话核心(ADR-0033):只追加的事件日志、收件口、投影与登记处、JSONL 持久化与投影缓存、旧记录转换要的补收尾 | —（零依赖） | `SessionLog`、`SessionEvent`、`AgentInbox`、`SessionStore`、`SessionPersistenceBinding`、`JSONLSessionPersistence` |
| `AgentCore` | 决策内核与跨能力类型 | SessionCore | `AgentLoop`、`LoopEvents`、`HookWire` / `LoopExternal`(外部挂钩的线格式)、`SessionRequestAssembly`、`ToolResultSlimming`、`RuleTableGateKeeper`、`ContextState`、`PermissionState` |
| `MCPServer` | MCP 客户端(ADR-0018):`mcp.json` 解析、本地 server 进程自管、远程 Streamable HTTP、工具投影与参数回转、会话(退避重连、调用超时、空闲断开)、钩子的两个入口(先连规则涉及的 server、按规则的时限调一次,ADR-0028 第 12 节) | AgentCore;MCP 官方 swift-sdk(外部) | `MCPClient`、`MCPClient+Hooks`、`MCPSession`、`MCPMountedTools`、`StdioServerProcess`、`LoginShellPath` |
| `RemoteBridgeProto` | 契约 `proto/vela/remote/v1/` 生成的 Swift 消息与服务(ADR-0036;`scripts/gen-proto.sh` 生成,不手改) | —(只依赖 grpc-swift-2 / grpc-swift-protobuf / swift-protobuf,外部) | 生成代码 |
| `RemoteBridge` | 手机遥控的 Mac 端(ADR-0036):gRPC 服务端(明文 h2c、keepalive、每个可连地址一个、不绑 `0.0.0.0`)、令牌鉴权与来源准入、按本机所在的网络判监听方案并跟着地址变化重听、配对码、「连着的手机」清单;默认不监听 | RemoteBridgeProto;grpc-swift-2 与 NIO 全家(外部) | `RemoteBridge`、`RemoteServer`、`AuthServerInterceptor`、`Admission` / `NetPolicy`、`ListenPlan`、`TokenStore`、`PairPayload` |
| `EventCore` | 事件地基：去重、盖章、落日志库、按路由表投递 | GRDB（外部） | `EventHub`、`EventStore`、`RouteTableLoader` |
| `TaskBoard` | 任务看板 | —（只依赖 Foundation） | `TaskLedger` |
| `Memory` | 主 Agent 的记忆：任务档案、检查点存档、笔记；记忆目录与候选清单；像密钥的字符串抹成占位符 | —（只依赖 Foundation） | `MemoryStore`、`MemoryCatalog`、`SecretRedactor` |
| `Transcriber` | 语音识别（混合内核 + 终稿） | AudioIn | `HybridTranscriber`、`SpeechAnalyzerEngine` |
| `AudioIn` | 麦克风采集与 PCM 组装 | — | `AudioEngineSource`、`PCMAssembler` |
| `Speaker` | 语音播报 | — | `AVSpeechSynthesizerAdapter` |
| `HotkeyCenter` | 全局热键注册与录制 | KeyboardShortcuts（外部） | `GlobalHotkeySource`、`HotkeyEngine` |
| `StatusSurface` | 会话期状态浮窗 | — | `StatusPanelController`、`SessionPhase` |
| `Permissions` | 系统权限检测与引导 | — | `PermissionCenter` |
| `UsageStats` | 用量统计 | — | `JSONUsageStatsStore` |
| `Provider` | LLM 供应商适配 | AgentCore | `OpenAICompatibleClient`、`LLMBenchmark` |
| `CommonTools` | 工具壳与注册表 | AgentCore / ComputerUse / ScreenContext / ShortcutsBridge / ProcessRunner | `ToolRegistry`、`ClickTool` 等 |
| `ComputerUse` | 输入合成与文本注入 | AgentCore | `CGEventPoster`、`TextInjector` |
| `ScreenContext` | 屏幕感知 | AgentCore | `AXSnapshotter`、`ScreenCaptureKitCapturer`、`FrontmostTracker` |
| `ShortcutsBridge` | 快捷指令桥 | ProcessRunner | `CLIShortcutsRunner` |
| `ProcessRunner` | 有界子进程 | — | `BoundedWait`、`SystemProcess` |
| `WebAccess` | 搜索与读网页(ADR-0048):一个接口、Parallel / Firecrawl / Exa / Tavily / RustXNG 五家适配器 | —（只依赖 Foundation） | `WebProvider`、`WebService` |

外部依赖原有四个：`KeyboardShortcuts`（热键）、`swift-markdown-ui`（对话窗口的 markdown 渲染）、`GRDB`（事件日志库，只有 `EventCore` 用）与 MCP 官方 `swift-sdk`(0.12.1,只有 `MCPServer` 用;连带 swift-system、swift-log 与 HTTP 传输用的 eventsource / swift-nio)。测试目标另用 `swift-syntax`(解析源码,扫出写死的样式数值,ADR-0029;只给测试)。手机遥控(ADR-0036)另带 grpc 与 NIO 全家:`grpc-swift-2`、`grpc-swift-nio-transport`、`grpc-swift-protobuf`、`swift-protobuf`、`swift-nio`(全部锁死版本),只有 `RemoteBridgeProto` 与 `RemoteBridge` 用。

## 二、一次 Agent 会话的运行时序

```mermaid
sequenceDiagram
    autonumber
    actor 用户
    participant HK as HotkeyCenter
    participant SC as SessionCoordinator
    participant UC as UtteranceCapture
    participant PC as PointingController（指点）
    participant HUB as EventHub
    participant MAIN as 主 Agent（MainAgentRunner）
    participant W as 干活 Agent（WorkerAgentRunner）
    participant SP as StatusSurface
    participant J as 会话日志（SessionLog）

    用户->>HK: 按住 Agent 热键
    HK->>SC: press(.agent)
    SC->>UC: run(until: release)（只管收音，不取消主 Agent）
    UC->>PC: begin（浮出指点工具栏与覆盖窗，工具键开始响应）
    用户->>PC: 装填指点工具（点工具栏 / 按住工具键），在屏上指
    PC->>PC: 手势 → 查元素、钉住（后台，各带预算）→ 屏上留记号
    用户->>HK: 松开
    PC-->>UC: 这一场的指点（按先后）
    UC->>HUB: input.utterance（原话 + 选区 + 这一场的指点）
    UC->>J: utterance（含录音）
    HUB->>MAIN: 投递（在跑就进插队格，空闲就开一轮）
    MAIN->>MAIN: AgentLoop（不观察屏幕；工具只有派活 / 停止任务 / 翻记录 / 记下来）
    MAIN->>HUB: task.<kind>（经产出句柄，深度与根序号随输入）
    HUB->>W: 投递（一件任务一次运行）
    W->>W: AgentLoop（每步重采 AX 快照，执行类工具经门控）
    W-->>SP: 等放行：对话窗口出审批卡，任务面板与小窗的卡上出按钮，只有一件在等时状态浮窗也出
    W->>HUB: task.completed / task.failed
    HUB->>MAIN: 投递结果（排队格，一条开一轮转述）
    MAIN->>SP: show(.speaking) + TTS（根事件是语音才念）
    MAIN->>J: 每条入账追加一个事件(一场对话一场会话)
```

听写是这条链的缩短版：`begin → partial 上屏 → 终稿 → TextInjector 三级回落（AX 直写 → ⌘V → 逐字）`，不经过 `AgentLoop`，也不产生 `input.utterance` 事件（ADR-0023 边界）。

对话窗口的字与语音各发成一条事件(`input.typed` / `input.utterance`)进同一个主 Agent、同一场长期对话,只是来源不同（打字的回应不念）。主 Agent 正在跑时来的话不打断它：进插队格，下一个步边界收进账；空闲时直接开一轮（ADR-0024 4.4）。

## 三、贯穿全仓的不变量

1. **装配单点**：产品路径上只有 `Sources/Vela/AppEnvironment.swift` 引用具体实现（`--selftest` 诊断入口除外）；其他模块只认协议。换 ASR / TTS / LLM / 注入实现 = 新实现 + 组装根改一行。
2. **循环单点**：`AgentCore.AgentLoop` 是全仓唯一决策循环，只做「观察 → 问模型 → 执行这一步的调用 → 回喂」（一步可以有几个调用：不用看最新屏幕的只读调用能同时跑，会改屏幕的一步只做一个，ADR-0026）。门控、预算是 `ToolExecuting` 装饰器；状态块、记忆目录、空转识别、一步多调用的规则、重试策略、收尾一问都是挂在循环事件实例（`LoopEvents`）上的钩子（ADR-0028），循环不认识它们中的任何一个。
3. **并发单点**：`SessionCoordinator` 保证同一时刻只有一场收音会话（听写、Agent 热键、对话窗口语音按钮），新按下 = 取消旧的那场并等它收尾。主 Agent 的运行不在这里：说出的话、打的字、任务结果都作为事件经 `EventHub` 进主 Agent，它自己的运行链保证同一时刻只跑一次运行，运行中来的输入进插队格或排队格、不打断（ADR-0024 4.4）；**停止 = `Task.cancel()`**，只能手动。
4. **依赖方向**：`Vela → Session → 能力模块 → AgentCore → SessionCore`，`EventCore`、`TaskBoard`、`Memory` 同样在叶子（互不 import）,`MCPServer` 只依赖 `AgentCore`,`RemoteBridge` 只依赖 `RemoteBridgeProto`(生成代码),这两个都不依赖别的 Vela 模块。`ComputerUse` 不 import `CommonTools / Session`，`ScreenContext` 不 import `ComputerUse`。
5. **一个能力 = 一块外部地基**（ADR-0022）：自带网络 API、进程、权限域或生命周期的才配独立模块；同基座的小工具留在原模块。
6. **一切跨模块接线在组装根**：模块间共享的实例（`AXSnapshotter`、`ContextState`、`ToolRegistry`、门控实现、`ChatFeed`）都由 `AppEnvironment` 建好再注入，模块内部不自建依赖单例。唯一的进程级全局是 `HotkeyCenter.SessionEscape`（会话期 Esc 拦截），也由组装根 `install` 与开关。

## 四、关键机制速查

| 机制 | 落点 | 要点 |
|---|---|---|
| 热键 → 会话 | `HotkeyCenter` + `main.swift routeHotkeys` | 事件不 await 会话；点按 = 打断，按住 = 会话，免提 = 切换 |
| 打断 | `AgentCommands` + `SessionCoordinator` + `SessionEscape` | Esc / 点按只停收音与主 Agent 当前这一轮，不碰任务；Esc 只在有收音会话、或主 Agent 这一轮在回应用户的话时占用（转述轮不占）；2s 看门狗防某步不响应取消把 Esc 卡死 |
| 会话延续 | `MainAgentRunner.recover()` + `Session.AgentSessions` | 主 Agent 全机一场长期对话;重启接回最近一场有内容的对话,读回同一条会话日志、补上崩溃留下的收尾,收件口里没读的输入接着处理(ADR-0024 4.3、ADR-0033 第 11.6 节);干活 Agent 一次性;前台同意按对话记(`AgentCore.ConversationBook`):换对话就作废,派出去的任务沿用派它那场的,压缩不清(ADR-0025 第 9 节) |
| 决策模型 | `Provider.OpenAICompatibleClient` | OpenAI 兼容 SSE；大脑与视觉两个实例；状态块 `<vela:ctx>` 走 `runtimeContext` 沉到请求尾部（前缀缓存） |
| 感知 | `ScreenContext.AXSnapshotter` + `Session.ScreenSensor` | 每轮重采 AX 快照，可交互元素带稳定 `[eN]`；截图只在 `look` 时按需 |
| 工具 | `CommonTools.ToolRegistry` + `Vela.CombinedTools` | 9 个动作工具 + `wait_script`、`stop_script`(等、停 `run_script` 放后台的命令,ADR-0039)+ `find_control` + `look`；工具失败用 `ToolResult.failure` 表达，只有中止才抛错。干活 Agent 开工前先让工具目录就绪(`prepare()`):挂了 MCP server 的,内建目录后面接上它的 `mcp__<server>__<tool>` |
| 联网 | `CommonTools.WebSearchTool` / `WebFetchTool` + `WebAccess` + `Vela.WebSettings` | 设置「联网」页给搜索与读网页各选一家(key 在钥匙串每家一条),每次调用现读;失败不换别家;长网页分页;都不问(ADR-0048) |
| 门控 | `AgentCore.GateChain` + `GatedExecutor` + `TaskCardApprover` | 一条有序规则链,一次调用合成一张卡:终端回车 / 注销 / ⌘Q / `quit_app` / `run_shortcut` / `read_image` / `run_script`(命令按删除覆盖、提权改系统、改写远端、外传碰凭据、看不清、操作别的应用归类;改 Vela 自己的偏好与脚本点名 Vela 直接拒) / 终端里打危险命令 / MCP 工具(模型编出来的工具名不弹审批;ADR-0018) / 高危控件与快捷键(发消息、删除、付款;放行后界面变了不执行) / 用前台。卡上是拒绝、始终允许、允许:高危的(发送、删除、付款、改系统、往外传这一类)每次都问、没有「始终允许」,前台被拒记到这场对话结束、任务不中止,其余拒绝 = 该任务失败(ADR-0024 4.2 第 6 条)。放行挂在任务名下(主 Agent 的挂在主 Agent 名下,ADR-0037),对话窗口的审批卡、任务面板的任务卡、恰好一件在等时的状态浮窗与手机都答得了,30 分钟没人处理按拒绝。前台开始用与用完了,浮窗说一句,用过的在对话里留一行(ADR-0025 第 9 节) |
| 权限档与「始终允许」 | `AgentCore.PermissionState` + `CommandTables` + `Vela.PermissionOptions` | 三档(只读规划 / 标准 / 自动放行),对话窗口上现选,重启后仍是上次选的;哪种来源开的轮与任务都按它(2026-12-24 用户定);「始终允许」按类记进 `~/.vela/always-allow.json`,带指纹,被外部改过的整份不加载;设置页可撤销,同一页的「这场对话里」列出这场对话里让用与被拒的前台,也可撤销(ADR-0025) |
| 用户 agent 配置 | `Vela.AgentProfileStore` + `Session.AgentProfile` | `~/.vela/agents/<id>.json` 一种干活 Agent 一个文件,同名覆盖内建的(`desktop`、`rewrite`;外部 agent `opencode`、`claude-code` 只能改说明与同时几件,ADR-0072),写了的字段换掉、没写的沿用;同一个目录里的 `main.json` 是主 Agent 的配置(同一个格式,内建的默认不挂 MCP、不整篇引用 skill,`observesScreen` / `usesScreen` / `maxConcurrent` 在它里面写了算错;换配置下一轮生效,ADR-0037);内建的加用户的一起进默认路由表(每种一个节点、三条路由)与主 Agent 能派的清单;每个文件配这种 agent 的系统提示词、能用哪些工具、引用哪些 skill、挂载哪些 MCP server;启动时读一次,运行中用 /reload 重新读,在跑的任务用开工时那份跑完(ADR-0031);坏文件不采用并提示(ADR-0016 第 1 条) |
| skill | `Vela.SkillLibrary` + `SkillMount` | `~/.vela/skills/` 下 `<name>.md` 或 `<name>/SKILL.md`(Agent Skills 开放标准),front-matter 带 `name`、`description`;干活 Agent 按名引用,开工时现读、正文接在系统提示词后面;主 Agent 一样能按名引用(配置里的 `skills`,ADR-0037),另有常驻在系统提示词里的 skill 目录,`load_skill` 按需取正文(目录跟着这个工具走),消息里写 `$名字` 点名(ADR-0030);读不出的只报它自己,引用了却没有的也提示;不像 skill 的文件(README.md)不管(ADR-0016 第 3 条、ADR-0030) |
| MCP | `MCPServer.MCPClient` + `Vela.MCPConfigLoader` / `MCPMounting` | `~/.vela/mcp.json` 按名字定义 server(本地 stdio:进程自管,在登录 shell 的 PATH 里找命令;远程 Streamable HTTP:写死的请求头),文件只认属主是自己、权限 600 的;agent 配置里按名挂载(主 Agent 的配置也能挂,内建的默认没挂,ADR-0037),每件任务 / 每一轮开工时现读、按需拉起;拉不起或退出按 2、4、8…最多 60 秒退避重连,空闲 5 分钟断开,应用退出前全部断开,本地 server 进程拿登录 shell 的 PATH,多台一起连;出事记日志并弹状态浮窗(带 stderr 最后几行)(ADR-0018);server 上的工具还能当循环的钩子用(下一行「循环的钩子」) |
| 改写选区 | `UtteranceCapture` + 干活 Agent `rewrite` | 选区随那句话作为资料(随机界符围栏)进主 Agent,由它派给 `rewrite`;原来的改写快路径随拆分退役 |
| 文本注入 | `ComputerUse.Injection` | 三级回落；实时上屏走 AX 直写，粘贴只动一次剪贴板 |
| 会话记录 | `SessionCore` 的 JSONL 持久化(经 `Session.AgentSessions` 建) | `~/.vela/sessions/` 一场一个 JSONL:首行会话头,之后一行一条会话事件;保留 30 天,原始录音 7 天;换成新格式之前的旧记录在新版第一次启动时转换,原文件挪进 `pre-0033/`、不删(ADR-0020、ADR-0033) |
| 事件总线 | `EventCore.EventHub` + `EventStore` | 去重 → 盖章（来源、序号、深度、根事件序号 `rootSeq`）→ 一次事务写事件与投递 → 叫醒节点；无人接只记录不唤醒；没落盘不投递，写盘失败报错不静默；深度只记录不设上限 |
| 投递与续读 | `EventStore` + `EventHub.connect` | 每次投递三态（待取 / 已取 / 出错）+ 每节点处理位置（cursor）；节点接上时 `.resume` 接着取待取的，或 `.replay(from:)` 从头重交；节点处理中产出的事件只经产出句柄 `EmitHandle` 交回 |
| 路由表 | `EventCore.RouteTableLoader` + `Vela.BuiltinRoutes` | 内建默认表 + `~/.vela/routes.json`（存在就整份替换）；校验不过沿用上一份有效的表并提示；监视目录热重载 |
| 入口配置 | `Vela.TriggerConfigLoader` + `TriggerRouteReloader` + `TriggerSources` | `~/.vela/triggers.json`(Webhook 与定时:端口、隧道放行的域名、两个清单),只认属主是自己、权限 600 的;读的时候新配置要当前路由表接得住才采用;写来自设置窗口的「Webhook 与定时」页(`TriggerSources.save`)与定时请求(`TriggerSources.perform`,由 `ScheduleRequestNode` 收 `scheduling.*`,ADR-0046),两条都在同一条队列上现读、改、写:先看当前路由表接不接得住,再让写出来的文本过一遍读的那一套校验,过了才原子写,写完立刻重读并换给两个入口源;文件仍可手改,监视目录热重载(ADR-0024 4.10、ADR-0035) |
| 任务看板 | `TaskBoard.TaskLedger` + `Vela.TaskBoardNode` | 收 `task.*` 建卡走列；启动先补发上次没跑完的任务的失败事件，再从 0 重放 |
| 插队与排队 | `SessionCore.AgentInbox`(会话日志的投影) + `AgentLoop` 步边界 | 插队格在步边界一次全收；排队格一轮做完取一条开一轮（任务结果三类经路由表进主 Agent 的排队格，原因是「已停止」的失败除外） |
| 循环的钩子 | `AgentCore.LoopEvents` + `LoopPoints` / `LoopBroadcasts` / `LoopBuiltins` + `HookWire` / `LoopExternal`;`Vela.HookMounting` | 循环只留骨架,从头到尾 22 个固定时刻各往事件实例发一次(14 个能给结论的点 + 8 种播报),挂上去的按注册先后一个个来;状态块、记忆目录、空转识别(连着被拦、同参数重复、连续失败三路信号)、一步多调用的规则、重试策略、收尾一问都是挂钩(ADR-0028、ADR-0026),循环不认识它们;两个运行器各自建实例、内建挂钩在运行器里注册(注册的先后只决定挂钩之间的先后,ADR-0033 第 11.3 节)。外部挂钩按事件的名字挂上来(载荷是 JSON):MCP 的钩子已接上——规则写在 `~/.vela/hooks.json`(哪个事件调哪个 server 的哪个工具),循环还在发的 18 个事件(14 个点与 4 种播报)都能挂,主 Agent 与干活 Agent 都接,每轮开头现读、先连 server 再挂,调用不过放行,失败当没意见(ADR-0028 第 12 节);用户配置的钩子留了位置没做(ADR-0028) |
| 会话日志与瘦身 | `SessionCore.SessionLog` + `AgentCore.SessionRequestAssembly` + `ToolResultSlimming` | 只追加的事件日志,给模型的历史、收件口、消息列表都是它的投影(ADR-0033);每条模型回复带接口回报的用量;超触发线时把过长工具结果换成短版追加、盖住原条目,原条目仍在日志里;触发线按最近一条带用量的回复校准字符估算(ADR-0026 第 3 节) |
| 手机遥控 | `RemoteBridge.RemoteBridge` + `Vela.PhoneSettingsModel` / `PhoneSettingsPage` | 默认不监听,在设置窗口的「手机」页打开(记在设置里,重启照旧)。令牌 `~/.vela/remote-token`(0600,第一次打开开关才生成)每次调用常量时间比对、先于来源;来源准入按监听地址所在的网:Tailscale 网段另问 `tailscale whois`,飞连与局域网只认 IPv4 私网三段,回环只认本机,没有「不拦」的档;每个可连地址一个服务端(明文 h2c,端口 7791),地址变化重判方案、先起缺的再停多的。配对码是二维码里的一行 JSON(地址、端口、令牌、机器名、全部能连的地址)。现在只注册了版本服务(ADR-0036 第 2 步) |
| 手机端(Android) | `android/`:`data.PreferencesPairingStore` + `net.GrpcRemoteLink` + `AppViewModel` | 配对存 DataStore(令牌、全部能连的地址、机器名;对上版本的那个地址下次排最前)。连接按优先级试地址,一个地址 6 秒没连上换下一个,一轮都没成歇 5 秒起翻倍重来(封顶 30 秒);连上后每 20 秒对一次版本。令牌被拒(UNAUTHENTICATED)停下等重新配对,来源被拒(PERMISSION_DENIED)留在通道上、换网后自己恢复。回到前台就连、退到后台就停;配对与前台两样里后到的那个负责补上(冷启动时前台回调先于配对读盘)。debug 包里有一个经 adb 送配对的钩子(ADR-0036 第 3 步) |
| UI 面 | `StatusSurface` / `Vela/Chat` / `Vela/Settings` | 状态浮窗是会话期临时面板；对话窗口常驻且可滚动；设置只在菜单里打开 |

数据根目录 `~/.vela`：`sessions/`（会话记录与录音）、`events.sqlite`（事件日志库）、`routes.json`（用户路由表，可选）、`triggers.json`（Webhook 与定时入口配置，可选，ADR-0024 4.10;设置窗口的「Webhook 与定时」页增删改,ADR-0035）、`schedule-state.json`（定时的处理进度）、`always-allow.json`（「始终允许」清单，ADR-0025）、`remote-token`（手机遥控的配对令牌，「手机」页第一次打开开关才生成，ADR-0036）、`memory/`（记忆，Markdown，不过期，ADR-0024 4.9）、`agents/`（用户定义的干活 Agent,可选,ADR-0016）、`skills/`（skill,可选,ADR-0016）、`mcp.json`（MCP server 定义,可选,含密钥,ADR-0018）、`hooks.json`（MCP 的钩子规则,可选,不含密钥,ADR-0028 第 12 节）、用量统计;`agents/`、`skills/`、`mcp.json`、`hooks.json` 这四样在设置窗口的「Agent 配置」页增删改(ADR-0038)；EventCore 不再读写 `events.jsonl`（ADR-0023 第 10 节第 1 条），ADR-0020 的旧目录搬迁仍会把它搬进 `~/.vela`；启动时从旧目录 `~/Library/Application Support/Vela` 搬迁（ADR-0020）。

## 五、当前未接线 / 已立项未实施

- **事件驱动线**：ADR-0023 与 ADR-0024 第 6 节的 0–8 步已全部落地（2026-12-12 至 12-14，最后一步合并 bcc86df）。`VELA_EVENT_DEMO=1` 的示例 tick 在默认路由表里无人接、只记录。Webhook 与定时的设置界面 2026-12-19 落地(ADR-0035)。还开着的：没人在场时的三级门控（ADR-0017）、ADR-0024 第 8 节「第一版不做」的各项。
- **只有 ADR、没有代码**：无人值守三级制（ADR-0017）。
- **MCP 与 skill**（ADR-0016 第 1、3 条、ADR-0018,2026-12-17 落地;主 Agent 用 skill 见 ADR-0030）设置界面 2026-12-20 落地(设置窗口的「Agent 配置」页,ADR-0038;文件仍可手改,运行中用 `/reload` 重新读,ADR-0031;agent 配置改了自动重新加载,ADR-0025 第 10 节)。还开着的:主 Agent 调 MCP 工具的放行没在真机上验过(ADR-0037);远程 server 只支持写死的请求头,没有 OAuth;MCP 出了问题不进事件总线,主 Agent 不知道;SDK 0.12.1 的回包里没有 `structuredContent`。
- **循环的钩子与循环健壮性**：ADR-0028 第 8 节两步都已落地（2026-12-17 至 12-18）——事件实例、22 个事件、循环每个时刻一行调用;ADR-0026 的各批次也已合并:用量读记与显示、估算锚定、出错重试、输出被截断、被打断的半句入账、一步多调用、空转识别三路信号、收尾一问、思考内容回传(设置里默认开;实施记录见 ADR-0026 第 14–19 节与第 5 节)。MCP 的钩子 2026-12-19 已接上(规则写在 `~/.vela/hooks.json`,14 个点与 4 种播报都能挂,ADR-0028 第 12 节)。钩子规则的设置界面 2026-12-20 有了(ADR-0038)。还开着的:用户配置的钩子来源(跑命令那一种)、钩子文件的自动重读(ADR-0028 第 9、12.8 节);真机复测还没做——重试、截断、并行读图都只在测试里用假模型验过(接口截断时流的原始形状探过了,应用怎么处理那条路没有);接口行为先按智谱官方文档核对过(2026-12-18,ADR-0026 第 18 节:补了结束原因里的「超出上下文窗口」与 429 里重试无用的一批),同日晚又做了一轮真实接口探针(第 19 节:截断时调用分片的样子、思考回传被接受且计入输入、32 路并发没有 429、没观察到缓存命中)。
- **HandToken**：`EventCore.HandToken` 已有实现与测试，生产代码没有调用方。
- **指点**：P1 / P2 已落地（2026-12-20）——hit-test → ref 钉住 → 「用户指了」；收音期间浮出工具栏、覆盖窗收手势、工具键按住装填，图钉与圈选两件（ADR-0019）。还开着的：真机手感与观感、Electron 上的圈选命中率都没验；圈选的裁剪小图已补——2026-12-29 起圈选取外接矩形的图，不再认元素（ADR-0049 第三轮）；截图工具属 P3。
- **手机遥控**:第 1、2 步已落地(2026-12-19、2026-12-20)——契约、`RemoteBridgeProto` / `RemoteBridge`、设置窗口的「手机」页;第 3 步(Android 骨架)2026-12-21 落地——手机端能扫码配对、连上、显示连接状态(ADR-0036 实施记录第 8 条)。第 4 步(对话)到第 7 步没开始:服务端现在只注册版本服务,手机连上来只能对上版本。真实网络下的行为(地址变化触发重判、真实 whois、飞连与局域网来源的准入、防火墙弹窗、keepalive 对真客户端的表现)都没验过,「手机」页的上屏观感也没看过(ADR-0036 实施记录第 7 条);手机端的真机验证只到装包、启动与配对写盘(那会儿手机锁着),连接与上屏、真实扫码都没验;浮在滚动内容上的层怎么糊,留给有滚动内容的那一步(实施记录第 8 条)。
- 已有的调试入口：`VELA_AGENT_DEMO=1`（跳过收音跑全管道）、`VELA_AGENT_POINTS`（假指点）、`VELA_EVENT_DEMO=1`、`--selftest`。

## 六、构建与部署

`swift build` / `swift test` 即可。发布走 `scripts/build-app.sh`：release 构建 → 组装 `Vela.app` → 苹果开发证书签名 → 装 `/Applications` → 重启。合并进 `develop` 会自动触发这一步（合并即部署），细节见 `docs/agents/develop-flow.md`。
