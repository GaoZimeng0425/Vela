# ADR-0001:模块化适配器架构(架构铁律)

- 状态:已接受(2026-10-16,决策图铺图会话用户拍板)
- 部分被 ADR-0011 修订:跨能力的核心类型(ToolCall/Conversation/LanguageModel 等)定义在 AgentCore,不再「产出方定义」
- 关联票:地图 Notes「架构铁律」;CONTEXT.md 词条「适配器(能力模块)」

## 背景

VoiceOS 的每个能力(ASR、TTS、LLM、文本注入、截图、热键、手势识别……)都存在多个候选实现(本地/云端、原生/第三方、免费/付费),且实测经验表明实现细节随时会因系统版本、上游 API、TCC 政策而失效。若能力实现散落在调用方代码里,一次替换会波及全仓。

## 决策

每个能力 = 一个独立模块,高内聚低耦合;**所有能力边界一律以适配器协议(Swift protocol)暴露**,调用方只依赖协议。换实现 = 新增一个遵循协议的类型 + 在组装层改一行注入,其余模块不动。

- 协议定义与实现放在同一模块目录(`Sources/<Module>/`),不设独立 "Protocols" 层。
- 组装(依赖注入)只发生在 App 入口与 preview/测试工厂。
- 模块间共享的类型(如 `ToolResult`、`ContextPack`)定义在产出方模块,消费方 import 它——不建公共 "Types" 大杂烩。

## 后果

- 正面:替换单点改(如 TTS 从 AVSpeechSynthesizer 换云端音色只动 TTS 模块);测试可注入 Mock 实现。
- 负面:协议设计需要前期斟酌,设计错了要改协议(影响所有实现);接受此成本。
- 实证:spike 阶段 LLMClient 三实现(Anthropic/OpenAI 兼容/Mock)互换单点已验证此模式。
