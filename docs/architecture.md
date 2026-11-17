# Vela 架构总览

> 2026-11-17 整理。依据 `Package.swift`、`Sources/` 实际代码与 `docs/adr/` 决策记录；结构变动时同步本文。
>
> 相关文档：领域词汇 `CONTEXT.md`；架构决策 `docs/adr/0001–0023`；开发与合并流程 `docs/agents/develop-flow.md`；路线图 `docs/roadmap.md`。

## 一句话

单个菜单栏进程（ADR-0002），代码按「能力适配器」拆成 **16 个库 + 1 个可执行**（ADR-0001 / ADR-0022）：**组装根 → 会话编排层 → 能力模块 → 内核**，依赖单向；产品路径上只有 `AppEnvironment` 认识具体实现，只有 `AgentLoop` 跑决策循环，只有 `SessionCoordinator` 管并发。

## 一、模块分层与依赖

```mermaid
flowchart TD
    subgraph ROOT["组装根：唯一认识具体实现的地方（ADR-0001）"]
        VELA["Vela 可执行<br/>AppEnvironment · main · AppMenu<br/>设置窗口 · 对话窗口"]
    end

    subgraph ORCH["编排层（Session）"]
        SESSION["SessionCoordinator<br/>同一时刻一个会话，新按下 = 打断"]
        DICT["DictationFlow<br/>听写：实时上屏 + 终稿"]
        AGENT["AgentFlow<br/>收音 → 循环 → 播报<br/>延续链 · 会话记录 · 指点"]
        SESSION --> DICT
        SESSION --> AGENT
    end

    subgraph CORE["内核：纯 Swift，无 AppKit"]
        AGENTCORE["AgentCore<br/>AgentLoop · Conversation · Gate<br/>LanguageModel · ToolSpec / ToolResult"]
        EVENTCORE["EventCore<br/>EventHub · EventLog · HandToken<br/>（有代码，生产未接线）"]
    end

    subgraph CAP["能力适配器：换实现只动这里 + 组装根一行"]
        ASR["Transcriber → AudioIn<br/>本地混合 ASR"]
        TTS["Speaker<br/>AVSpeechSynthesizer"]
        HOTKEY["HotkeyCenter<br/>KeyboardShortcuts 外部包"]
        STATUS["StatusSurface<br/>单窗多态状态浮窗"]
        PERM["Permissions<br/>TCC 检测与引导"]
        STATS["UsageStats<br/>JSON 用量统计"]
        PROVIDER["Provider<br/>OpenAI 兼容 SSE 客户端<br/>大脑 + 视觉两个实例"]
        COMMON["CommonTools<br/>9 个动作工具 + find_control + look<br/>ToolRegistry"]
        CUA["ComputerUse<br/>CGEvent 合成<br/>Injection 文本注入"]
        SCREEN["ScreenContext<br/>AX 快照 / ref 表<br/>截图 / 点位解析"]
        BRIDGE["ShortcutsBridge → ProcessRunner<br/>有界子进程运行"]
    end

    VELA --> SESSION
    VELA --> AGENTCORE
    VELA --> EVENTCORE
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

    SESSION --> ASR
    SESSION --> CUA
    SESSION --> SCREEN
    SESSION --> STATUS
    SESSION --> TTS
    SESSION --> STATS
    SESSION --> AGENTCORE

    PROVIDER -.->|实现 LanguageModel| AGENTCORE
    COMMON -.->|实现 ToolExecuting| AGENTCORE
    CUA -.->|实现 EventSynthesizing / TextTyping| AGENTCORE
    SCREEN -.->|实现 ElementResolving / Sensing| AGENTCORE
    COMMON --> CUA
    COMMON --> SCREEN
    COMMON --> BRIDGE
```

读图的三个要点：

- **`AgentCore` 是零依赖的叶子**，全仓共享类型都在它这里：`AgentLoop`（唯一循环）、`Conversation`（只追加日志）、`LanguageModel`（模型中立协议）、`ToolCall / ToolResult / ToolSpec`、门控 `Gate`。`Provider`、`CommonTools`、`ComputerUse`、`ScreenContext` 都只是实现它的协议，彼此不互相 import。
- **`Session` 是唯一同时认识能力模块的编排层**：`AgentFlow` 把模型、工具、传感器、面板、门控都当协议吃进来；具体实现仍由 `AppEnvironment` 注入。
- **`EventCore` 没有画错位置**：它有 hub、日志、来源与订阅协议，但生产代码里没有订阅者、没有真实事件源，`runEventAgent` 也没有调用方（ADR-0023 提议改为路由表 + 节点，尚待拍板）。

### 模块清单

| 模块 | 职责 | 内部依赖 | 关键实现 |
|---|---|---|---|
| `Vela`（可执行） | 组装根、菜单栏、设置、对话窗口、`--selftest` | 全部 16 个库 | `AppEnvironment`、`main.swift` |
| `Session` | 会话编排、会话记录、指点、对话消息流 | Transcriber / ComputerUse / StatusSurface / Speaker / UsageStats / ScreenContext / AgentCore | `SessionCoordinator`、`AgentFlow`、`DictationFlow`、`SessionJournal` |
| `AgentCore` | 决策内核与跨能力类型 | —（零依赖） | `AgentLoop`、`Conversation`、`RuleTableGateKeeper`、`ContextState` |
| `EventCore` | 事件地基 | — | `EventHub`、`EventLog` |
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

外部依赖只有两个：`KeyboardShortcuts`（热键）与 `swift-markdown-ui`（对话窗口的 markdown 渲染）。

## 二、一次 Agent 会话的运行时序

```mermaid
sequenceDiagram
    autonumber
    actor 用户
    participant HK as HotkeyCenter
    participant SC as SessionCoordinator
    participant AF as AgentFlow
    participant ASR as Transcriber
    participant SP as StatusSurface
    participant LOOP as AgentLoop
    participant EXE as 执行器链
    participant TOOL as 工具 / 能力模块
    participant LLM as Provider
    participant J as SessionJournal

    用户->>HK: 按住 Agent 热键
    HK->>SC: press(.agent)
    SC->>SC: 取消旧会话 → 等它收尾
    SC->>AF: run(until: release)
    AF->>ASR: begin()
    ASR-->>SP: partial 流式字幕
    用户->>HK: 松开
    HK->>SC: release(.agent)
    SC-->>AF: ReleaseSignal 触发
    AF->>ASR: endAndFinalize() 终稿
    AF->>J: utterance（含录音）
    AF->>SP: showHeard + show(.thinking)

    alt 有选区且是改写指令
        AF->>EXE: type_text 覆盖选区（经门控）
    else 普通 Agent 任务
        AF->>LOOP: run(conversation)
        loop 最多 30 步（每步只放一个调用）
            LOOP->>TOOL: sensors.observe() 每轮重采 AX 快照
            LOOP->>LLM: stream(system + 日志 + 工具目录 + ctx)
            LLM-->>LOOP: textDelta / tool_calls
            LOOP->>EXE: execute(call)
            EXE->>EXE: StreakBudget（拦连环 look）
            EXE->>EXE: ContextTracking（采样前台）
            EXE->>EXE: Gate（规则表 → 面板放行 / 拒绝）
            EXE->>TOOL: 真执行（AX / CGEvent / 脚本 / 截图）
            TOOL-->>LOOP: ToolResult（含 effect 分档）
        end
        LOOP-->>AF: LoopOutcome / LoopAborted
    end

    AF->>SP: show(.speaking) + TTS（仅语音发起）
    AF->>J: session-end（结局 / 放行规则）
    AF->>AF: 存 lastLog → 30 分钟窗内可延续
```

听写是这条链的缩短版：`begin → partial 上屏 → 终稿 → TextInjector 三级回落（AX 直写 → ⌘V → 逐字）`，不经过 `AgentLoop`，也不产生 `input.utterance` 事件（ADR-0023 边界）。

对话窗口的字与语音走同一条 `AgentFlow` 与同一条延续链，只是 `source` 不同（文字发起不 TTS）。

## 三、贯穿全仓的不变量

1. **装配单点**：产品路径上只有 `Sources/Vela/AppEnvironment.swift` 引用具体实现（`--selftest` 诊断入口除外）；其他模块只认协议。换 ASR / TTS / LLM / 注入实现 = 新实现 + 组装根改一行。
2. **循环单点**：`AgentCore.AgentLoop` 是全仓唯一决策循环，只做「观察 → 问模型 → 执行一个调用 → 回喂」。门控、预算、状态块都是 `ToolExecuting` 装饰器，循环不认识它们。
3. **并发单点**：`SessionCoordinator` 保证同一时刻只有一个会话 Task。热键、对话窗口打字、对话窗口语音、事件四个入口都收口到这里；**打断 = `Task.cancel()`**，新按下 = 取消旧会话并等它收尾。
4. **依赖方向**：`Vela → Session → 能力模块 → AgentCore`，`EventCore` 同样在叶子。`ComputerUse` 不 import `CommonTools / Session`，`ScreenContext` 不 import `ComputerUse`。
5. **一个能力 = 一块外部地基**（ADR-0022）：自带网络 API、进程、权限域或生命周期的才配独立模块；同基座的小工具留在原模块。
6. **一切跨模块接线在组装根**：模块间共享的实例（`AXSnapshotter`、`ContextState`、`ToolRegistry`、门控实现、`ChatFeed`）都由 `AppEnvironment` 建好再注入，模块内部不自建依赖单例。唯一的进程级全局是 `HotkeyCenter.SessionEscape`（会话期 Esc 拦截），也由组装根 `install` 与开关。

## 四、关键机制速查

| 机制 | 落点 | 要点 |
|---|---|---|
| 热键 → 会话 | `HotkeyCenter` + `main.swift routeHotkeys` | 事件不 await 会话；点按 = 打断，按住 = 会话，免提 = 切换 |
| 打断 | `SessionCoordinator` + `SessionEscape` | Esc 只在会话期占用；2s 看门狗防某步不响应取消把 Esc 卡死 |
| 会话延续 | `AgentFlow.makeConversation` | 30 分钟窗、预算 120 条；放行记忆与状态块按**延续链**隔离（ADR-0014） |
| 决策模型 | `Provider.OpenAICompatibleClient` | OpenAI 兼容 SSE；大脑与视觉两个实例；状态块 `<vela:ctx>` 走 `runtimeContext` 沉到请求尾部（前缀缓存） |
| 感知 | `ScreenContext.AXSnapshotter` + `Session.ScreenSensor` | 每轮重采 AX 快照，可交互元素带稳定 `[eN]`；截图只在 `look` 时按需 |
| 工具 | `CommonTools.ToolRegistry` | 9 个动作工具 + `find_control` + `look`；工具失败用 `ToolResult.failure` 表达，只有中止才抛错 |
| 门控 | `AgentCore.Gate` + `GatedExecutor` + `PanelApprover` | 规则表：终端回车 / 任意 ⌘Q / `run_shortcut` / `quit_app` / `run_script`；拒绝 = 中止整场 |
| 改写快路径 | `AgentFlow.rewriteSelection` | 有选区先一次调用改写，否则转普通循环 |
| 文本注入 | `ComputerUse.Injection` | 三级回落；实时上屏走 AX 直写，粘贴只动一次剪贴板 |
| 会话记录 | `Session.SessionJournal` | `~/.vela/sessions/` 一场一个 JSONL；保留 30 天，原始录音 7 天（ADR-0020） |
| 事件总线 | `EventCore.EventHub` | 去重 → 盖章 → 落盘 → 按订阅分发；无人认领只记录不唤醒 |
| UI 面 | `StatusSurface` / `Vela/Chat` / `Vela/Settings` | 状态浮窗是会话期临时面板；对话窗口常驻且可滚动；设置只在菜单里打开 |

数据根目录 `~/.vela`：`sessions/`（会话记录与录音）、`events.jsonl`（事件日志）、用量统计；启动时从旧目录 `~/Library/Application Support/Vela` 搬迁（ADR-0020）。

## 五、当前未接线 / 已立项未实施

- **事件驱动线**：`EventHub` 有完整地基，但生产没有订阅者与真实事件源，只有 `VELA_EVENT_DEMO=1` 的示例 tick（只记录）。ADR-0023 提议把订阅闭包换成「路由表 + 节点 + 产出句柄 + 根事件序号」，尚待拍板。
- **只有 ADR、没有代码**：AgentProfile（ADR-0016）、无人值守三级制（ADR-0017）、MCP 桥（ADR-0018）。
- **指点**：P1 已落地（hit-test → ref 钉住 → 「用户指了」）；覆盖窗、工具栏、工具键、圈选、截图工具属 P2/P3（ADR-0019）。
- 已有的调试入口：`VELA_AGENT_DEMO=1`（跳过收音跑全管道）、`VELA_AGENT_POINTS`（假指点）、`VELA_EVENT_DEMO=1`、`--selftest`。

## 六、构建与部署

`swift build` / `swift test` 即可。发布走 `scripts/build-app.sh`：release 构建 → 组装 `Vela.app` → VelaDev 稳定签名 → 装 `/Applications` → 重启。合并进 `develop` 会自动触发这一步（合并即部署），细节见 `docs/agents/develop-flow.md`。
