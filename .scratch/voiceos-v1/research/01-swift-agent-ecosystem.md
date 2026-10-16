# VoiceOS v1 调研:Swift Agent 生态(2025–2026)

- 日期:2026-10-16
- 方法论:结论逐条追溯一手信源(官方仓库 README / Apple 官方文档与 WWDC 文字稿 / Google 官方弃用公告);GitHub 元数据(star、最近 push、release)经 `gh api` 于 2026-10-16 实测。查不到的明确标注「未查到」。
- 服务对象:VoiceOS v1「语音驱动 macOS 代理」——流式调 LLM → tool_use → 本地执行 → 回传 → 循环。

## TL;DR

1. **无一家 LLM 厂商提供"官方 Swift API SDK"**(OpenAI / Anthropic / Google 的官方 SDK 均为 Python/TS;`openai` 与 `anthropics` 组织下核实无 Swift API SDK)。Swift 侧全部是社区 SDK。
2. 社区 SDK 中只有 **MacPaw/OpenAI** 一个达到"事实标准"成熟度(0.5.3,2026-10-11 发布,持续活跃);Anthropic 侧最强的社区 SDK 是 jamesrochabrun/SwiftAnthropic(2.2.2,2026-04);Google 官方 Swift SDK **已弃用归档**,官方路线改指 Firebase AI Logic。
3. **手写薄客户端完全可行且是社区主流姿势**:`URLSession.bytes(for:)` + `for try await line in bytes.lines` + 一个 ~60 行 SSE 解析器,结构化并发天然解决取消;swift-async-algorithms(1.1.7,Apple 官方)对 SSE 本身非必需,对 UI 合流有用。
4. Apple Foundation Models(WWDC25,macOS 26):3B 参数 2-bit、**4096 token 上下文**、约 120 tok/s、支持 tool calling 与 @Generable,但官方自述"不擅长世界知识与高级推理"→ **当 agent brain 不够格,当本地兜底/路由/结构化提取够格**。WWDC26(macOS 27 世代)开放 `LanguageModel` protocol 接第三方(Claude 官方仓库、Gemini via Firebase、MLX 本地模型),"同一套 API 混本地/云端"已有官方路径,但无自动路由、多数处于预览。
5. Swift 版 agent 框架(swift-ai-sdk、SwiftAgent、AgentSDK-Swift 等)全部 0.x、单一作者、一两年内 API 不稳 → **对本项目(适配器铁律)不值得引入;手写 agent loop(约 300 行)更干净**。

---

## 1. Swift LLM SDK 现状

### 1.1 对比表(元数据 2026-10-16 经 gh 实测)

| SDK | 官方性 | 活跃度 | 流式 SSE | Tool calling | async/await | 平台 | 备注 |
|---|---|---|---|---|---|---|---|
| **MacPaw/OpenAI** | 社区(MacPaw 维护) | push 2026-10-14;**0.5.3 @ 2026-10-11**;2,949 stars | ✅ `chatsStream(query:)` 返回 `ChatStreamResult`;Responses API 返回 `ResponseStreamEvent` 流 | ✅ `FunctionDefinition` + `ToolChoice`;含远程 MCP 工具(`mcpTool`) | ✅ 一等公民(`for try await`);另有闭包/Combine 变体与 `CancellableRequest` | Apple 平台 + Linux(SPM) | 事实标准;README 已覆盖 gpt-5.x 系模型;还能以 `.relaxed` 解析选项打 Gemini/DeepSeek/OpenRouter 等 OpenAI 兼容端点 |
| **jamesrochabrun/SwiftAnthropic** | 社区 | push 2026-04-18;**2.2.2 @ 2026-04-18**;253 stars | ✅ `streamMessage(parameters)`(SSE,`content_block_delta` 等事件)、扩展思维流式 | ✅ 自定义 `Tool.function`(JSON Schema)、`ToolChoice(auto/any/tool)`、托管工具(text_editor/code_execution)、Web Search | ✅ 全 async/await + `AsyncThrowingStream` | iOS 15+ / macOS 12+ / Linux(AsyncHTTPClient) | 跟进到 Anthropic 2025 能力(Skills、code_execution_20250825 等);半年一发节奏 |
| **fumito-ito/AnthropicSwiftSDK** | 社区 | push 2026-02-12;18 stars | ✅ `streamMessage`(SSE chunk) | ✅ 经 `@FunctionCalling` 宏 + FunctionCalling-AnthropicSwiftSDK 扩展 | ✅ | Apple 平台 | 用户提到的 **jumper046/AnthropicSwiftSDK 已消失(GitHub 404)**,此为同名替代之一,体量小 |
| **Google generative-ai-swift** | ~~官方~~ | **已弃用并归档**("Obsolete - DO NOT USE",README 最后更新 2026-05) | — | — | — | — | 官方 README 指示改用 **Firebase AI Logic** |
| **Firebase AI Logic**(firebase-ios-sdk 内 `FirebaseAILogic`) | 官方(Google) | firebase-ios-sdk 持续活跃(push 2026-10-16) | ✅ 文档有流式响应路径 | ✅ function calling / code execution / grounding | ✅ | iOS 15+ / **macOS 12+** | 代价:引入整个 Firebase 依赖 + Firebase 项目 + App Check(2026-07 起对 Gemini 强制);对单用户本地 App 偏重 |
| **tthew/anthropic-swift-sdk** | 社区 | 2026-05 有更新 | ✅(SSE) | ✅ | ✅ | iOS/macOS | 小众(搜索结果自述,未逐项实测) |

### 1.2 各家要点

**MacPaw/OpenAI**(推荐基准)
- 维护:986 commits,release 0.5.3(2026-10-11),距调研日 5 天——生态里最活跃。
- 流式 + 工具调用:流式 delta 里含 tool call 事件;**分片参数需自行累积**(与裸 HTTP 一致,SDK 不替你拼 `tool_calls.arguments`)。
- API 覆盖:Responses / Chat Completions(含音频多轮)/ Tools / MCP / Images / Audio / Structured Outputs / Embeddings / Moderations / Files;Assistants 已随 OpenAI 下线而弃用。
- 注意:类型体系庞大(Chat/Responses 两套),全量引入会让 SDK 类型渗透进你的领域层。

**Anthropic 侧**(无官方 Swift SDK)
- `anthropics` 组织下仅有 `swift-markdown-ui` / `swift-markdown`(gh 实测),**无官方 API SDK**。
- **jumper046/AnthropicSwiftSDK:仓库已不存在(404)**——用户背景中的印象已过时。
- 社区现状:SwiftAnthropic(jamesrochabrun)最完整;fumito-ito 版可用但小众;另有 AnthropicKit、tthew 版(未逐一实测,标注存疑)。
- 2026-06 起新变量:Anthropic **官方**发布了 `anthropics/ClaudeForFoundationModels`(325 stars,push 2026-10-07)——把 Claude 接进 Apple FoundationModels 框架(见 §3.3),这是 Anthropic 在 Apple 平台的第一方存在形式。

**Gemini 侧**
- 官方 `google-gemini/deprecated-generative-ai-swift` 已归档,README 原话:"Do not use this repository. Use Firebase AI Logic instead."
- Firebase AI Logic:macOS 12+、streaming、function calling 都有,但要拖 Firebase 项目/App Check;另有 WWDC26 后的 `GeminiLanguageModel` 路线(§3.3)。
- 结论:**对单用户本地 App,Gemini 优先级可后置;若要接,走 OpenAI 兼容端点或 Firebase AI Logic。**

---

## 2. 手写薄客户端的推荐姿势

### 2.1 核心模式:`URLSession.bytes(for:)` 逐行读 SSE

WWDC21 "Use async/await with URLSession"(`URLSession.bytes` 返回 bytes 的 AsyncSequence,`bytes.lines` 按行切)是基础;社区通用 LLM 流式姿势:

```swift
let (bytes, response) = try await session.bytes(for: request)
guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
    throw LLMError.badStatus(...)
}
for try await line in bytes.lines {
    if line.hasPrefix("data:") {
        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if payload == "[DONE]" { break }                 // OpenAI 约定
        let chunk = try JSONDecoder().decode(Delta.self, from: Data(payload.utf8))
        await yield(chunk)                                // 转发给上层
    }
}
```

### 2.2 最小 SSE 解析器(SSE 规范要点,~60 行)

SSE 帧格式:事件以**空行**分隔;`data:` 可多行(需拼接,行间插 `\n`);`event:`/`id:`/`retry:`;冒号开头为注释行(**服务端常用作 keep-alive,必须忽略而非当错误**);CRLF/LF 均要兼容。

```swift
struct SSEEvent { var event: String?; var data: String = "" }

struct SSEParser {
    private var current = SSEEvent(data: "")
    /// 每喂一行,返回 0 或 1 个完整事件(遇空行即派发)
    mutating func feed(_ raw: String) -> SSEEvent? {
        let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
        if line.isEmpty {                       // 事件边界
            defer { current = SSEEvent(data: "") }
            return current.data.isEmpty ? nil : current
        }
        if line.hasPrefix(":") { return nil }   // keep-alive 注释
        if line.hasPrefix("data:") {
            let d = line.dropFirst(5)
            current.data += current.data.isEmpty
                ? String(d) : "\n" + String(d)   // 多行 data 拼接
        } else if line.hasPrefix("event:") {
            current.event = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }
}
```

Anthropic Messages 流式即是标准 SSE + JSON 事件序列(`message_start` / `content_block_start` / `content_block_delta` / `content_block_stop` / `message_delta` / `message_stop`);**tool 入参以 `input_json_delta` 分片到达,必须累积后再 JSONDecoder 解码**。OpenAI Chat 流式则看 `choices[].delta.tool_calls[].function.arguments` 分片累积。

### 2.3 `AsyncThrowingStream` 包装(把 SDK 细节关进门里)

```swift
func stream(request: URLRequest) -> AsyncThrowingStream<SSEEvent, Error> {
    AsyncThrowingStream { continuation in
        let task = Task {
            do {
                let (bytes, resp) = try await session.bytes(for: request)
                try Self.throwIfBad(resp)
                var parser = SSEParser()
                for try await line in bytes.lines {
                    if let event = parser.feed(line) {
                        continuation.yield(event)   // backpressure 由 for-await 自然传导
                    }
                }
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }
        continuation.onTermination = { _ in task.cancel() }   // 消费者取消 → 拆 HTTP
    }
}
```

### 2.4 取消(Task cancellation)

- 结构化并发下取消是干净的:外层 `Task.cancel()` → `bytes.lines` 的 `for try await` 抛 `CancellationError`(或 `URLError.cancelled`)→ `onTermination` 再兜住拆连接。无需手写取消标志位。
- agent loop 里对"用户打断语音"只需 cancel 当前 loop Task;工具执行内部自行检查 `Task.isCancelled` / `try Task.checkCancellation()`。

### 2.5 超时

- `URLRequest.timeoutInterval(forRequest)` 在 CFNetwork 语义上是**相邻数据到达的空闲超时**(不是总时长)——对流式正好:首 token 慢会被掐,而持续吐 token 的长回答不会被误杀。总时长用 `timeoutInterval(forResource)`。
- 更细的首 token 看门狗(可选):

```swift
func withWatchdog<T: Sendable>(seconds: Duration, _ body: () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(for: seconds)
            throw LLMError.firstTokenTimeout
        }
        let result = try await group.next()!
        group.cancelAll()          // 输家被取消,URLSession 连接随之拆除
        return result
    }
}
```

### 2.6 swift-async-algorithms 是否有用

- 仓库 `apple/swift-async-algorithms`,Apple 官方,**1.1.7 @ 2026-09-30**,活跃。
- 对 SSE 解析本身**非必需**(`bytes.lines` 已够);有价值的是:`debounce`/`throttle`(语音 UI 的字幕合流)、`merge`(多路事件汇入 UI)、`chunks`(缓冲)、`removeDuplicates`。按需再引,不必预置。

### 2.7 已知坑(信源见 §6)

- 长连接被系统/网络层中断:kCFErrorDomainCFNetwork **-303**(Stack Overflow 有长期讨论)——流式层必须可重试,并保留"已累积部分文本"。
- 经代理/VPN 时 chunk 边界与 `bytes.lines` 切行偶发不齐:SSE 解析器按行喂即安全(2.2 的写法)。
- **未查到**公认唯一的"最小 SSE 解析范例"权威出处;onmyway133、Nick Arner 等文章与各家 SDK 内置解析器思路一致(§2.2 即该共识的浓缩)。

---

## 3. Apple Foundation Models 框架(WWDC25 → WWDC26)

### 3.1 WWDC25(macOS 26 / iOS 26 世代)事实

| 维度 | 事实 | 信源 |
|---|---|---|
| 模型 | **~3B 参数,2-bit 量化**,on-device,系统内置不增 App 体积,可离线 | WWDC25 S286 文字稿 |
| 上下文窗口 | **4096 token/会话**(输入+输出+工具结果全部计入;超限抛 `exceededContextWindowSize`) | TN3193 文档摘要 + Apple 开发者论坛 |
| 吞吐 | ~**120 token/s**(speculative decoding,Apple Silicon) | Apple ML 官方技术报告 |
| 入口 | `SystemLanguageModel.default` + `availability` 检查;**需 Apple Intelligence 支持且已启用的设备** | 官方文档 |
| 结构化输出 | `@Generable` / `@Guide`(宏生成 schema,约束解码保证合法);支持运行时动态 schema | WWDC25 S301 |
| Tool calling | `Tool` 协议(name/description + `@Generable struct Arguments` + `async call`);**session 自动执行、结果回插 transcript、可并行多次调用**;name/description 逐字进 prompt | WWDC25 S301 |
| 流式 | `streamResponse(to:)` 返回 AsyncSequence,元素为**快照**(`PartiallyGenerated`),配 SwiftUI 友好;非 delta | WWDC25 S286 |
| 会话 | `LanguageModelSession` 有状态(transcript),超限官方建议:裁剪 transcript(保留 instructions+最近轮)或总结压缩 | WWDC25 S301 / TN3193 |
| 平台 | iOS 26 / iPadOS 26 / **macOS 26 (Tahoe)** / visionOS(无 watchOS/tvOS) | 官方文档 |

### 3.2 结论:本地兜底可行还是玩具级?

**"当 agent brain":不够(接近玩具级)。** 理由:
1. 4096 token 上下文对 agent loop 是硬伤——系统提示 + 多轮工具调用 + 工具结果(文件内容、命令输出)很快爆窗;多轮 agent 恰是最吃上下文的形态。
2. 官方自述该模型"擅长总结、提取、分类,**不擅长世界知识和高级推理**"(S286)——工具编排/多步规划质量不可期待云端模型水平。
3. 3B 量级 + 无联网 → 复杂指令遵循与函数选择准确率有限。

**"当本地兜底/辅助角色":可行且有真实价值。**
- 适用:语音转写后的意图分类、槽位提取(@Generable 约束解码免费保证 JSON 合法)、命令路由、无网/无 key 时的降级短回复、隐私敏感文本的本地改写。
- 混合(云端 brain + 本地小模型干杂活)是 Apple 官方与 Google(见 3.3)都在推的方向。

### 3.3 WWDC26(macOS 27 世代,2026-06)重大变化:框架开放

- 框架定位升级为"**用原生 Swift API 集成任意大语言模型**":第三方实现公开的 **`LanguageModel` protocol** 即可接入,与 Apple 模型走同一套 API(tool calling、guided generation 均可用)。
- 官方页面列出的接入方(gh 实测仓库均存在):
  - **Anthropic Claude**:`anthropics/ClaudeForFoundationModels`(325 stars,push 2026-10-07)——Anthropic 第一方;
  - **Google Gemini**:经 Firebase iOS SDK(`GeminiLanguageModel`,预览期走 `wwdc26-preview` 分支,iOS/macOS 27+;支持 LanguageModelSession/@Generable/Tool/流式/多模态;需 App Check;**无自动本地/云端路由**,由开发者显式选模型);
  - **Apple 自家**:`apple/coreai-models`(on-device 模型导出与运行,2,190 stars)、`ml-explore/mlx-swift-lm`(MLX 本地开源 LLM,837 stars)。
- 其他 WWDC26 议题:Dynamic Profiles(可切换模型/温度/推理级别/工具集,共享会话,S242)、Evaluations 框架、`fm` CLI(需 macOS 27)、App 使用 Private Cloud Compute(对 Small Business Program 成员有免费额度与每日上限——条款细节未逐条核实)。
- **对本项目**:如果最低版本敢上 macOS 27,FoundationModels 的 `LanguageModelSession` 本身就构成"协议 + 可替换实现"的第三条腿(本地 3B / Claude / Gemini / MLX 同 API);若最低版本是 macOS 26,则只有本地 SystemLanguageModel 可用。

---

## 4. 现成 Swift agent 框架

### 4.1 对比表(元数据 2026-10-16 实测)

| 框架 | 定位 | 版本/活跃度 | 流式 | 工具/MCP | 评价 |
|---|---|---|---|---|---|
| **teunlao/swift-ai-sdk** | Vercel AI SDK 的 Swift 原生移植,36 个 provider 模块 | v0.19.0 @ 2026-07-15(155 stars,push 2026-10-16) | ✅ | ✅ tools/MCP/结构化输出/中间件 | 最像"Swift 版 Vercel AI SDK";**0.x、API 未稳、单人主导**;作 provider 层参考价值高 |
| **SwiftedMind/SwiftAgent** | 仿 FoundationModels 设计哲学的跨平台 agent SDK(@SessionSchema/@Tool/grounding) | 0.8.0 @ 2026-01(228 stars) | ✅ | ✅ | API 漂亮,但 2026-01 后无 release;个体项目 |
| **fumito-ito/AgentSDK-Swift** | OpenAI Agents SDK 的 Swift 复刻(tools/guardrails/多 agent) | 0.0.3 @ 2025-09(36 stars,push 2026-10) | — | ✅ | 极早期 |
| **huggingface/AnyLanguageModel** | FoundationModels API 的 drop-in 多 provider 替身(换 import 即可) | 无 release 信息(952 stars,push 2026-10-16,huggingface 官方组织) | ✅(随 session API) | ✅ Tool/ToolExecutionDelegate | 值得关注;本质是"FoundationModels 形状的统一层" |
| **kevinhermawan/AgentChat** | 曾有的统一 LLM 聊天抽象 | **仓库已不存在(404)**;作者相关 swift-llm-chat-* 停在 2025 年中 | — | — | 已死,勿选 |
| **fumito-ito/AnthropicSwiftSDK** 等单厂 SDK | 见 §1 | | | | |
| OpenAI 官方 Agents SDK Swift 版 | **不存在**(gh 实测 `openai` 组织无 Swift 仓库;官方仅 Python/JS) | — | — | — | 用户前提有误,予以纠正 |
| LangChain 系 Swift 版 | **未查到**活跃维护、社区公认的主流实现(如实标注) | — | — | — | |
| "Voltage" | 用户提到的名字:**未查到**任何叫 Voltage 的 Swift AI/agent 框架;疑与 VoltAgent(TypeScript 平台)或 swift-ai-sdk 混淆 | — | — | — | |

### 4.2 值不值得用?

**不值得。** 共性风险:0.x 版本、API 随上游(OpenAI/Vercel)联动剧变、单一作者巴士因子、抽象层会把你锁进别人的模型类型体系。而我们要的 agent loop 本体只是一段循环(收流 → 判 tool_use → 执行 → 回传 → 再循环),与"适配器铁律(每能力 = 协议 + 可替换实现)"配套时,**自己的 300 行永远比别人的 3000 行可控**。这些框架的真正价值是**参考实现**(尤其 swift-ai-sdk 的 provider 抽象与 AnyLanguageModel 的 FoundationModels 形状统一)。

---

## 5. 综合推荐(适配器铁律)

**明确建议:手写薄客户端,不用 SDK 作为核心依赖。**

1. **自持协议层**(铁律的"协议"半边):定义自己的 `LLMClient` 协议(流式事件枚举:`textDelta / toolCallBegan / toolCallDelta / toolCallEnd / done / error`)与 `ToolDescriptor` 协议;agent loop 只依赖这两个协议,不 import 任何 SDK 类型。
2. **第一轮实现两个薄适配器**(铁律的"实现"半边,各 ~200-300 行):
   - `AnthropicClient`:Messages API + SSE(§2.2 解析器 + `input_json_delta` 累积);
   - `OpenAIClient`:Chat Completions 或 Responses + SSE(`tool_calls.arguments` 累积,`[DONE]`)。
   URL、鉴权、模型名全部进配置。这两家覆盖了绝大多数可用模型(OpenAI 兼容端点:DeepSeek/OpenRouter/Groq/本地 vLLM)。
3. **为什么不引 SDK**:SDK 的价值在"全覆盖 API 类型"(图片、音频、批处理…),而 agent loop 只用其中 ~10%;引入 MacPaw/OpenAI 会让两套庞大类型(Chat+Responses)渗入领域层,并在 provider 之间制造不对称(Anthropic 侧没有同等成熟度的 SDK,终归要手写一个)。手写薄层两边对称、可测、可替换。
4. **本地兜底**:macOS 26 上用 FoundationModels 做分类/槽位提取/降级回复(@Generable 免费拿合法 JSON);**不把 on-device 3B 当 brain**。若未来最低版本升到 macOS 27,可把 `LanguageModelSession`(Claude/Gemini/MLX 适配器)作为 `LLMClient` 的第三个实现接入同一协议——这与铁律天然契合。
5. **可从生态借的零件**而非依赖:MacPaw/OpenAI 的请求/响应类型定义(当 JSON 参考)、swift-ai-sdk 的 provider 划分思路、swift-async-algorithms 的 `debounce/throttle`(语音字幕 UI)。

**风险与后续验证项**:SSE 长连接 -303 断连的重试策略(§2.7);Anthropic tool 入参累积与 OpenAI 索引拼装的单测;FoundationModels availability 在无 Apple Intelligence 机器上的降级路径;"Voltage"与 LangChain-Swift 如有更新信源需补查。

---

## 6. 信源列表

### 官方一手
- WWDC25 Session 286 "Meet the Foundation Models framework"(文字稿):https://developer.apple.com/videos/play/wwdc2025/286/
- WWDC25 Session 301 "Deep dive into the Foundation Models framework"(文字稿):https://developer.apple.com/videos/play/wwdc2025/301/
- Foundation Models 官方文档:https://developer.apple.com/documentation/foundationmodels
- Apple Foundation Models framework 官方页(WWDC26 更新,第三方模型与 LanguageModel protocol):https://developer.apple.com/foundation-models-framework/
- TN3193 管理 on-device foundation model 上下文窗口(4096 token):https://developer.apple.com/documentation/technotes/tn3193-managing-the-on-device-foundation-model-s-context-window
- Apple Intelligence Foundation Models 技术报告(120 tok/s、speculative decoding):https://machinelearning.apple.com/research/introducing-Apple-foundation-models
- Apple Newsroom:Foundation Models 框架发布(2025-09-29):https://www.apple.com/newsroom/2025/09/apples-foundation-models-framework-unlocks-new-intelligent-app-experiences/
- WWDC21 "Use async/await with URLSession"(bytes(for:) 依据,笔记):https://wwdcnotes.com/documentation/wwdc21-10095-use-asyncawait-with-urlsession
- anthropics/ClaudeForFoundationModels(Anthropic 官方,gh 实测存在):https://github.com/anthropics/ClaudeForFoundationModels
- apple/coreai-models:https://github.com/apple/coreai-models
- ml-explore/mlx-swift-lm:https://github.com/ml-explore/mlx-swift-lm
- apple/swift-async-algorithms(1.1.7 @ 2026-09-30):https://github.com/apple/swift-async-algorithms
- google-gemini/deprecated-generative-ai-swift(官方弃用公告):https://github.com/google-gemini/deprecated-generative-ai-swift
- Firebase AI Logic get-started(macOS 12+、流式、function calling):https://firebase.google.com/docs/ai-logic/get-started
- Firebase 博客:Apple Foundation Models + Gemini(2026-06-09,预览,wwdc26-preview):https://firebase.blog/posts/2026/06/apple-foundation-models-gemini
- Peter Friese:Hybrid AI with Foundation Models + Gemini:https://peterfriese.dev/blog/2026/hybrid-ai-apple-foundation-models-gemini

### SDK / 框架仓库(gh 实测元数据)
- MacPaw/OpenAI(0.5.3 @ 2026-10-11):https://github.com/MacPaw/OpenAI
- jamesrochabrun/SwiftAnthropic(2.2.2 @ 2026-04-18):https://github.com/jamesrochabrun/SwiftAnthropic
- fumito-ito/AnthropicSwiftSDK:https://github.com/fumito-ito/AnthropicSwiftSDK
- jumper046/AnthropicSwiftSDK(**404,已消失**):https://github.com/jumper046/AnthropicSwiftSDK
- tthew/anthropic-swift-sdk:https://github.com/tthew/anthropic-swift-sdk
- teunlao/swift-ai-sdk(v0.19.0;论坛发布帖 2025-10):https://github.com/teunlao/swift-ai-sdk / https://forums.swift.org/t/unified-ai-sdk-for-swift-native-port-of-vercel-ai-sdk/82888
- SwiftedMind/SwiftAgent(0.8.0):https://github.com/SwiftedMind/SwiftAgent
- fumito-ito/AgentSDK-Swift(0.0.3):https://github.com/fumito-ito/AgentSDK-Swift
- huggingface/AnyLanguageModel(952 stars,极活跃):https://github.com/huggingface/AnyLanguageModel
- finnvoor/OAuthLanguageModels(Claude/Codex 后端):https://github.com/finnvoor/OAuthLanguageModels
- kevinhermawan 仓库清单(AgentChat 已不存在):https://github.com/kevinhermawan?tab=repositories
- openai / anthropics 组织仓库(证实无官方 Swift API SDK):https://github.com/orgs/openai/repositories / https://github.com/orgs/anthropics/repositories

### 技术文章 / 讨论(二手,已尽量与一手对齐)
- onmyway133:How to stream SSE with URLSession in Swift:https://github.com/onmyway133/blog/issues/1056
- Nick Arner:Working with Server-Sent Events in Swift:https://nickarner.com/notes/working-with-server-sent-events-in-swift---november-16-2021
- Stack Overflow:SSE 长连接 kCFErrorDomainCFNetwork -303:https://stackoverflow.com/questions/44459070/
- Apple 开发者论坛:exceededContextWindow:https://developer.apple.com/forums/thread/797208
- Reddit:4096 上下文的 WWDC lab 确认:https://www.reddit.com/r/swift/comments/1lalhae/
- InfoQ:AnyLanguageModel 报道(2025-11):https://www.infoq.com/news/2025/11/anylanguagemodel
- Anthropic:Advanced tool use(2025-11):https://www.anthropic.com/engineering/advanced-tool-use

### 未查到 / 存疑
- "Voltage" Swift AI 框架:未查到(GitHub 与 Web 双路检索)。
- LangChain 系活跃 Swift 主流实现:未查到。
- Swift 论坛 2026-07 "Introducing Swift AI SDK" 帖(https://forums.swift.org/t/88287):多次抓取超时,正文未核实,不确定与 teunlao 项目关系。
- PCC 免费额度具体条款、FoundationModels 第三方适配对 `streamResponse` 的完整支持面:未逐条核实。
