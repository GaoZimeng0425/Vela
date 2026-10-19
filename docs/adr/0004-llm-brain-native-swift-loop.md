# ADR-0004:LLM 大脑 = 原生 Swift agent loop 直连 API,手写薄客户端

- 状态:已接受(2026-10-16,票 01)
- 部分被 ADR-0011 取代:客户端改为中立 `LanguageModel` + OpenAI 兼容 SSE 流式实现;循环迁入 AgentCore.AgentLoop;决策用 glm-5.3 文本模型,视觉降为 look 工具
- 关联:spike `spikes/agent-loop/`(5/5 测试,双端点真机验证)

## 背景

大脑路线候选:复用 agent CLI 子进程 / 官方 SDK / 手写薄客户端。GLM coding plan 的 key 只在专属端点可用(`https://api.z.ai/api/coding/paas/v4` OpenAI 协议、`https://api.z.ai/api/anthropic` Anthropic 兼容),多数 SDK 不认非标 base URL 或流式行为有坑;子进程方案的 UI 进度流与上下文包注入都很别扭。

## 决策

- 手写**薄 SSE 客户端**(无第三方依赖),统一 `LLMClient` 适配器协议,两实现:`AnthropicClient` / `OpenAICompatibleClient`(+`MockClient` 测试)。
- `AgentLoop` actor:流式(StreamEvent:thinkingDelta/textDelta/toolCall*)→ 工具执行(`ToolRegistry`,并行调用)→ 结果回喂 → 循环,`maxRounds` 上限。
- 端点/模型配置:GLM 双端点均计套餐积分,**双协议任选,默认 OpenAI 兼容端点**(最稳);模型 **glm-5.3**(文本)/ **glm-5.3-flash**(视觉,每轮带图的 Agent 会话全程用它,见 ADR-0010)。
- 协议差异要点(实现时的坑):Anthropic 扁平 `input_schema` + 对象 `input` + 所有 tool_result 拼一条 user 消息;OpenAI 嵌套 `function.parameters` + 字符串 `arguments` + 每调用一条 role:"tool";流式 `input_json_delta.partial_json`(串行)vs `delta.tool_calls[]`(index 路由);GLM 需 `tool_stream: true`,thinking 走 `delta.reasoning_content`,`tool_choice` 仅 auto。

## 后果

- 正面:零 SDK 依赖,流式/工具调用行为完全可控,已真机验证(含并行工具调用)。
- 负面:协议演进要自己跟(上游加字段);接受——协议面小,两实现各 <300 行。
- key 安全:存 Keychain(或环境变量读取),绝不落仓库/日志。
