# VoiceOS v1 规格

- 状态:定稿待实施(2026-10-16,决策图 `.scratch/voiceos-v1/` 11 票全部完成)
- 消费方式:按里程碑逐模块实施,`/implement-spec` 可直接以本文为输入
- 决策依据:`docs/adr/0001–0010`;术语以 `CONTEXT.md` 词汇表为准
- 全局验收基准:**中英混合语音**(下称「混合基准」)

---

## 1. 产品定义与范围

**VoiceOS** = 语音驱动的 macOS 代理,单用户日用。两大模式 + 一个多模态输入 + 一个回述通道:

| 能力 | 定义 |
|---|---|
| 听写 | 按住热键说话 → 实时转写上屏 → 松手终稿替换,直接进当前焦点输入框,不过大脑 |
| Agent 模式 | 按住专属热键(或免提切换)说话 → 大脑结合上下文包决策 → 本地九工具执行(含门控)→ 结果可 TTS 播报 |
| 圈选手势 | Agent 会话中画圈指代「说的是这块」→ 冻结帧 + 墨迹 + badge 进上下文;涂鸦撤销 |
| TTS 回述 | Agent 结果朗读,原生 AVSpeechSynthesizer 起步 |

**非目标**(地图 Out of scope,超出即拒绝):驱动其他 AI 应用(凭据逆向)、手机遥控、Windows/跨平台、多用户/账号/遥测/服务端/分发、Write 模式与系统集成(v1.x 再议,见 §7)。

## 2. 全局约束

1. **架构铁律**(ADR-0001):每个能力 = 独立模块 + 适配器协议,换实现只动一个模块。
2. **单进程**(ADR-0002):SwiftUI app 菜单栏常驻;拆 helper 触发条件见该 ADR,不预设。
3. **Swift 6 + SwiftUI,只支持作者当前 macOS 大版本**(ADR-0003),AppKit 只用于窗口/事件底层。
4. 单用户本机自用:不做权限分级、不做防呆,崩溃可重启。
5. LLM key 存 Keychain;任何日志/截图不落 key 与转写正文以外的用户内容(本地无遥测)。

## 3. 架构总览

### 3.1 模块图(→ = 依赖)

```
AppShell(组装/生命周期)
 ├→ HotkeyCenter ──────────────┐(事件:dictateDown/Up、agentDown/Up、toggleHandsFree)
 ├→ AudioIn(录音管道) ─→ Transcriber(SpeechAnalyzer 流式 + whisper.cpp 终稿)
 ├→ StatusSurface(menu bar + 状态浮窗,单窗多态)
 ├→ Session(会话编排,听写/Agent 两流程)
 │    ├→ Transcriber / TextInjector(听写直插)
 │    └→ Brain(AgentLoop + LLMClient 适配器)
 │         ├→ ContextPackager(每轮重采:整屏截图/AX 摘要/选中文本/环境)
 │         │    └→ ScreenCaptor(SCScreenshotManager)
 │         ├→ ToolCatalog(九个 AgentTool,并行执行)
 │         │    ├→ TextInjector(type_text/select_all/delete_selection)
 │         │    └→ InputSynth(press_key/click/move_mouse/scroll,CGEvent)
 │         └→ GateKeeper(规则表 → allow/confirm)
 ├→ GestureLayer(GestureCore 识别 + 会话期覆盖窗)
 │    └→ FreezeCapture(冻结帧管线 → 冻结帧 JPEG 进 ContextPackager)
 ├→ Speaker(TTS 适配器)
 └→ Permissions(权限引导与状态检查)
```

### 3.2 数据流

**听写**:HotkeyCenter 按下 → AudioIn 开录 → Transcriber 流式部分结果(实时上屏,经 TextInjector 增量替换)→ 松手 → whisper.cpp 终稿 → TextInjector 终稿替换 → 状态浮窗淡出。

**Agent**:热键按下(或免提开启)→ 说话(状态浮窗字幕)→ 松手 → ContextPackager 采包 → Brain 循环(流式 → 工具调用 → GateKeeper → 执行 → 结果回喂)→ 完成 → Speaker 播报 + 浮窗展示。会话中任何时刻可圈选(GestureLayer)→ FreezeCapture 出冻结帧 → 下一轮上下文包附带(`[img N]` 时间对齐标记)。

## 4. 模块规格

> 每模块:职责 / 接口(协议签名)/ 依赖 / 验收标准 / 来源。所有协议定义与实现同模块(ADR-0001)。签名允许实施时微调,语义与回落顺序不许改。

### 4.1 AppShell

- **职责**:组装依赖(唯一允许 new 具体实现的地方)、app 生命周期、菜单栏常驻(`MenuBarExtra`)、全局单例持有。
- **接口**:无协议(组装层)。提供 `AppEnvironment`(所有适配器实例的容器)供 preview/测试替换。
- **验收**:app 启动后菜单栏出现图标;⌘Q 不退出(菜单显式退出);更换任一适配器为 Mock 可整体启动(编译期证明解耦)。

### 4.2 HotkeyCenter(ADR-0006)

- **职责**:fn 双路(flagsChanged 63 + keyDown 0xB3/179,300ms 去重)、⌃⌥、⌘⌥Space 三注册;CGEventTap 自建(watchdog 重装、防自环、additive 观察模式)。
- **接口**:
```swift
struct HotkeyEvent: Sendable { enum Kind { case dictateDown, dictateUp, agentDown, agentUp, toggleHandsFree } ; let kind: Kind }
protocol HotkeySourcing: Sendable { var events: AsyncStream<HotkeyEvent> { get } }
```
- **依赖**:无(最底层)。
- **验收**:单测——合成 NSEvent 序列验证双路去重;HITL——fn/⌃⌥/⌘⌥Space 三键真机触发与松开事件成对;tap 被系统卸载后 ≤2s 自动重装(人为 `CGEventTapEnable(false)` 模拟)。

### 4.3 AudioIn(录音管道)

- **职责**:单一 AVAudioEngine 输入会话,一路 PCM 供多消费者(实时转写 + 终稿重解码 + 未来环形缓冲)。
- **接口**:
```swift
protocol AudioSourcing: Sendable { func start() async throws; func stop() async -> AudioChunkSequence /* 整段 PCM */ }
```
- **验收**:单测——start/stop 后可重入;录音会话与系统其他音频输入使用者(会议 app)不互斥崩溃(打断通知处理);HITL——麦克风权限引导后 30 分钟连续按住/松开无泄漏(CPU/内存平稳)。

### 4.4 Transcriber(ADR-0005)

- **职责**:混合两段式——按住期间 SpeechAnalyzer(zh-CN)流式部分结果;松手 whisper.cpp large-v3-turbo 整段重解码出终稿。
- **接口**:
```swift
protocol Transcribing: Sendable {
    func begin() async throws -> AsyncStream<PartialTranscript>   // 实时部分结果
    func endAndFinalize() async throws -> String                 // 终稿(替换部分结果)
}
```
- **依赖**:AudioIn。
- **验收**:单测——注入假 PCM(预录 wav)验证两段管道与替换语义;真人(作者)混合基准词表 30 句(日常指令 + 技术词如 "SwiftUI"、"markdown"、"重构"),终稿字错率主观可接受(≤10% 目标,超标则记录并进 §7 复议云端);首字 ≤300ms、终稿 ≤1s(本机实测,写进 selftest 输出)。

### 4.5 TextInjector(ADR-0007)

- **职责**:三级回落注入(AX 直写带前后校验 → ⌘V hidSystemState 配方 → 逐字符 0xCC);axHostile 名单跳过 AX;安全字段跳过并上报。
- **接口**(沿用 NemoNoise 语义):
```swift
enum InjectionOutcome: Sendable { case injectedAX, injectedPaste, injectedKeystroke, skippedSecureField, failed(reason: String) }
protocol TextInjecting: Sendable {
    func captureTarget()                      // 记录焦点目标(增量替换锚点)
    func inject(_ text: String) async -> InjectionOutcome
    func replaceSinceCapture(with text: String) async -> InjectionOutcome  // 听写终稿替换部分结果
}
```
- **依赖**:无(AX + CGEvent + Pasteboard)。
- **验收**:单测——注入 Mock AX 树验证回落顺序与假成功检出;HITL 广覆盖清单(备忘录、Safari 地址栏、Chrome/Electron 输入框、微信、终端、Xcode)× {中文、英文、混合、多行、500 字长文本} 全通过;`skippedSecureField` 在密码框正确触发。

### 4.6 Brain(LLMClient + AgentLoop)(ADR-0004)

- **职责**:手写薄 SSE 客户端双协议(Anthropic/OpenAI 兼容);AgentLoop actor 流式 → 工具 → 回喂循环,maxRounds 上限;glm-5.3-flash 全程带图。
- **接口**(spike 已落地,直接迁移 `spikes/agent-loop/` 的 AgentCore):
```swift
protocol LLMClient: Sendable { var name: String { get }; func stream(_ request: LLMRequest) -> AsyncThrowingStream<StreamEvent, Error> }
// LLMRequest 含 system/tools/messages(含图像 part);StreamEvent: thinkingDelta/textDelta/toolCallStart/toolCallDelta/messageDone
```
- **依赖**:无(被 Session 依赖);工具经 ToolRegistry 注入。
- **验收**:单测——spike 的 5 个测试全数迁移通过(Mock 流式、并行工具、两协议格式各一、中断);真机——GLM OpenAI 兼容端点完成「读屏幕→单工具→文字总结」往返;流式中断(拔网)→ 会话以错误结束不挂死,状态浮窗显示失败。

### 4.7 ToolCatalog(九工具)(ADR-0009)

- **职责**:九个 AgentTool 实现 + ToolRegistry;schema 带 `risk{safe,confirm}`;ToolResult 纯文本 ≤2K。
- 工具与实现底座:`type_text`/`select_all`/`delete_selection` → TextInjector;`press_key`/`click`/`move_mouse`/`scroll` → InputSynth(CGEvent 合成);`open_app` → NSWorkspace;`read_window_text` → AX 读焦点窗口。
```swift
protocol InputSynthesizing: Sendable {   // InputSynth 适配器(供未来换实现/隔离拆分)
    func postKey(_ key: KeySpec, modifiers: Set<Modifier>) async throws
    func click(at point: CGPoint, button: MouseButton) async throws
    func move(to point: CGPoint) async throws
    func scroll(_ delta: ScrollDelta, at point: CGPoint) async throws
}
```
- **验收**:单测——每工具参数 JSON 解析与非法参数报错;`ToolResult` 超 2K 截断;HITL——九工具各一条真实指令(记进 selftest 清单);并行调用无交叉污染(spike 已验,回归)。

### 4.8 GateKeeper(ADR-0008)

- **职责**:工具调用前置规则表(初版:终端 app 上的 `enter`、任意 `⌘Q` → confirm;`delete_selection` 直通);放行后本会话同类自动放行,松键重置;`risk.confirm` 作静态兜底。
- **接口**:
```swift
enum GateDecision: Sendable { case allow; case confirm(reason: String) }
protocol GateKeeping: Sendable { func decide(call: ToolCall, frontmostApp: String?, sessionApprovals: Set<RuleID>) -> GateDecision }
```
- **依赖**:无(纯函数 + 数据表)。
- **验收**:单测——规则表全分支(前台 app 维度、会话内放行记忆、超时未放行 → 大脑收到「用户未放行」tool_result);HITL——终端里让大脑跑 `ls` 触发 enter 门控,放行按钮可用、30s 超时取消各验一次。

### 4.9 ContextPackager(ADR-0010)

- **职责**:每轮重采上下文包;裁剪顺序 压 AX→截断 AX→丢选中,图永不裁;环境四件套。
- **接口**:
```swift
struct ContextPack: Sendable { let screenshotJPEG: Data; let focusedWindowSummary: String; let selectedText: String?; let environment: EnvironmentFacts; let frozenShots: [FrozenShot] /* 圈选冻结帧 */ }
protocol ContextSourcing: Sendable { func collect(frozen: [FrozenShot]) async throws -> ContextPack }
```
- **依赖**:ScreenCaptor(整屏 ≤1600px JPEG85)、AX 读取。
- **验收**:单测——AX 摘要压平格式与 6K 截断、选中文本 2K 截断、裁剪顺序;真机——含冻结帧的包以 `[img N]` 顺序标记注入消息,glm-5.3-flash 能正确引用圈选内容(见 4.11 联合验收)。

### 4.10 FreezeCapture(ADR-0010)

- **职责**:圈选冻结帧管线——干净帧(排除自身窗口)、窗口识别(重叠 ≥0.5 用窗口边界,否则 +140px)、墨迹/badge 合成(不翻转 CTM,`y_up = outH − y_topdown`)、MAX_SHOTS=8、帧年龄(普通 1.5s/按住 4s)+ NSWorkspace 前台切换失效。
- **接口**:
```swift
struct FrozenShot: Sendable { let badge: Int; let jpeg: Data; let windowName: String? }
protocol FreezeCapturing: Sendable { func capture(gesture: Gesture, badge: Int, screen: NSScreen) async throws -> FrozenShot }
```
- **依赖**:ScreenCaptor、GestureLayer 的 Gesture 结构。
- **验收**:迁移 spike `spikes/gesture-capture/` 的 `--selftest`(合成椭圆过真实检测器,几何断言 + 产物人工核验);单测——cropRect 钳制、窗口识别评分、badge 上限;HITL——真机圈三个不同 app 窗口,产物对齐(内容正立/墨迹圈住目标/badge 左上)。

### 4.11 GestureLayer(ADR 无独立票,来源 08+10)

- **职责**:GestureCore(gDetect 移植,默认参数沿用原版)驱动;**会话期临时覆盖窗**(会话外不存在,热键松开统一拆除——修掉 spike 常驻挡屏与 ESC 依赖焦点的坑:拆除由 Session 控制 + 全局 keyDown monitor 兜底);圈→FreezeCapture,涂鸦→撤销最近一笔;8 笔红墨拒绝。
- **接口**:
```swift
protocol GestureSourcing: Sendable { var gestures: AsyncStream<GestureEvent> { get } }  // .circle(Gesture) / .scribble
```
- **依赖**:无。
- **验收**:单测——GestureCore 4 测试迁移通过;HITL——手感回归(圈/涂鸦/多笔/跨屏各一次);**联合验收**:圈选某窗口内容提问,大脑回答正确引用该窗口内容(端到端多模态闭环)。

### 4.12 Speaker(TTS)

- **职责**:朗读文本;v1 原生实现,适配器给未来云端音色留位。
- **接口**:
```swift
protocol Speaking: Sendable { func speak(_ text: String, lang: String) async throws; func stop() }
```
- **验收**:单测——长文本分句入队;HITL——中英混合句子播报自然(不逐字母读英文、中文不卡顿);热键重按打断播报立即生效(≤100ms 静音)。

### 4.13 StatusSurface(ADR 来源 07)

- **职责**:菜单栏(MenuBarExtra:模式开关/权限状态/退出)+ **状态浮窗单窗多态**(NSPanel:nonactivating/floating/canJoinAllSpaces/fullScreenAuxiliary,锚主屏底部中央)。形态:听写(流式字幕,终稿替换)/ 思考 / 执行(工具行=工具名+参数摘要,最近 3 条滚动,失败标红,confirm 时放行按钮)/ 播报(结果文字 + 停止按钮)。会话结束 5s 淡出;热键重按=打断。
- **接口**:SwiftUI `View` + `SessionPhase` 状态枚举;浮窗**绝不夺取键盘焦点**(nonactivating)。
- **依赖**:Session 的状态流。
- **验收**:单测——phase 状态机迁移;HITL——四形态视觉检查、浮窗下打字不断焦(听写中在输入框持续手打)、双屏时浮窗只在主屏、5s 淡出。

### 4.14 Permissions

- **职责**:首次启动引导与状态巡检:录屏(「录屏与系统录音」)、设备控制与数据访问、麦克风、🌐键→无操作提示(ADR-0006);显式展示当前缺哪项、点按钮直达系统设置对应面板;有拒绝记录的权限项提示「需手动打开」(实测:拒绝过则永不弹窗)。
- **验收**:单测——状态判定矩阵(每权限 on/off/undetermined × 引导文案);HITL——全新状态下引导一次走通;权限齐备后巡检绿灯。

## 5. 里程碑(顺序即优先级)

**M1 听写闭环**(HotkeyCenter→AudioIn→Transcriber→TextInjector→StatusSurface 听写形态→Permissions)
验收:按住 fn/⌃⌥ 说话,备忘录/Safari/微信三处混合基准句子,实时上屏 + 松手终稿替换,首字 ≤300ms、终稿 ≤1s;三键真机可用;无权限死路。

**M2 Agent 操控**(Brain→ContextPackager→ToolCatalog→GateKeeper→Speaker→状态浮窗全形态)
验收:免提/按住进入 Agent,真实任务三件套各通过——①「打开备忘录新建一条,写 <混合文本>」(type_text)②「这个窗口讲了什么」(read_window_text + 截图)③终端里「帮我跑 ls」(enter 门控放行);结果 TTS 播报可打断;打断/失败路径不挂死。

**M3 圈选手势**(GestureLayer→FreezeCapture→上下文包挂载)
验收:联合验收——圈某窗口问内容,回答正确引用;涂鸦撤销、8 笔上限、会话结束覆盖窗必拆;冻结帧对齐(内容正立/墨迹/badge)。

**M4 打磨**(全模块)
验收:30 分钟连续混合会话无崩溃无泄漏;注入广覆盖清单全绿;TTS 语速/音色参数可调(菜单);冻结帧热帧缓存与帧年龄(如需);selftest 清单(ASR 词表、注入矩阵、九工具)固化为一条命令回归。

## 6. 测试策略

- **单测**:一切纯逻辑(规则表、协议格式、坐标换算、状态机、回落顺序)用 Mock 适配器;不 mock 的只有真实 AVAudioEngine/SCScreenshotManager/AX,后者走 selftest。
- **selftest 模式**(沿用 spike 惯例):app 带 `--selftest <suite>`,跑注入矩阵/九工具/冻结管线,产物与几何断言输出到控制台——供 agent 与人都能一键回归。
- **HITL 清单**(沙箱发不出 CGEvent/起不了 GUI 的既知约束):注入、热键、手势手感、ASR 真人、TTS 听感——按 §4 各模块验收栏执行,命令预敲好由用户回车。
- 构建:SwiftPM 多 target(每模块一 target);`strings 二进制 | grep` 抽查增量构建真伪(踩过的坑)。

## 7. 风险与未定项(雾,实施中逐一消解)

| 项 | 状态 | 消解时机 |
|---|---|---|
| ASR 混合准确率真人实测 | 无公开基准 | M1 首次,不达标复议云端实现(仅换 Transcriber) |
| fn 吞键(🌐键→无操作)可靠性 | 社区证据冲突 | M1 HotkeyCenter 开发时 spike |
| 注入广覆盖(浏览器/Electron/微信) | NemoNoise 名单有预期 | M4 清单全跑 |
| request_screenshot 按需截图 | v1 全程 flash 带图 | token 瓶颈时评估 |
| Write 模式 / 系统集成 / 免提唤醒词 / MCP 桥接 / 会话历史 / 多显示器细节 | 明确不进 v1 | v1.x 决策图 |
| 拆 helper | 触发条件见 ADR-0002 | 条件出现时 |

## 8. 参考与产物索引

- 逆向报告:`docs/research/voiceos-analysis.md`;手势算法提取件 `research/gesture-code.js`
- 决策图:`.scratch/voiceos-v1/map.md` + `issues/01–11`;调研 `.scratch/voiceos-v1/research/`
- Spikes(代码直接迁移源):`spikes/agent-loop/`(Brain/协议)、`spikes/text-injector/`(注入配方)、`spikes/gesture-overlay/`(GestureCore)、`spikes/gesture-capture/`(FreezeCapture+selftest)
- 注入配方生产参照:`~/Documents/Learn/macos/NemoNoise/NemoNoise/Services/Output/TextInjector.swift`
- ADR:`docs/adr/0001–0010`
