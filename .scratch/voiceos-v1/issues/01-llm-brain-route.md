# 01 LLM 大脑路线

Type: grilling
Status: resolved

## Question

大脑放在哪、走什么通道?候选:

- (a) **原生 agent loop**:Swift 直连一家多模态 LLM API(Anthropic / OpenAI / GLM …),自己写 tool-use 循环、流式、打断;
- (b) **复用本地 coding-agent CLI 当脑**:spawn claude-code / opencode 之类,吃它现成的 agent 循环与 MCP 生态;
- (c) 混合(如 (a) 为主、特定任务委派 (b))。

评估维度:「语音→看屏幕→操控」多模态回路的支持质量、工具调用可靠性、延迟(说话完到首动作)、成本、可控性(打断/确认)、维护面。注意架构铁律:LLM 通道本身也是适配器模块,选路线 ≠ 锁死提供商,但 loop 所有权归属必须定。

背景:`docs/research/voiceos-analysis.md` 的「云端大脑 + 本地手脚」架构(原版本地不跑模型,ConnectRPC 服务端决策)。

产出:路线拍板 + 提供商初选(可后换)+ agent loop 所有权归属。

## Answer

**决策:路线 (a) 原生 Swift agent loop,直连 LLM API,不引入任何 SDK。已实现、已测试(离线)。**

### 调研结论(全量见 research/01-swift-agent-ecosystem.md 与 research/01-llm-api-tooluse-formats.md)

1. **生态事实**:无任何 LLM 厂商提供官方 Swift SDK(Google Swift SDK 已弃用归档);社区侧仅 MacPaw/OpenAI 成熟;Swift agent 框架全部 0.x、单人主导 → 引入即被别人的类型体系锁死。手写薄客户端(核心 ~300 行)是社区主流姿势,与适配器铁律天然契合。
2. **Apple Foundation Models**(本地 3B、4096 token 上下文、~120 tok/s):当 brain 是玩具级(上下文硬伤+官方自述不擅长推理);当本地兜底/意图分类/@Generable 结构化提取可行。macOS 27 起 `LanguageModel` protocol 开放第三方,未来可作为 LLMClient 的第三实现(Claude/Gemini/MLX 同 API)。
3. **GLM 编程套餐关键事实**:套餐 key **不能**调按量 API 端点("API calls outside the plan are not available");只能走专用端点——OpenAI 协议 `https://api.z.ai/api/coding/paas/v4`(最稳)、Anthropic 兼容 `https://api.z.ai/api/anthropic`(是否计套餐额度官方表述有张力,需实测)。套餐内模型仅 **glm-5.3**(纯文本、1M 上下文)与 **glm-5.3-flash**(视觉/截图、1M),旧名自动路由。GLM 流式特有:`tool_stream: true` 才分片下发工具调用;`tool_choice` 仅支持 auto;思考文本走 `delta.reasoning_content`。
4. **双协议 tool-use 差异**(适配器必须各归各序列化):Anthropic 扁平 `input_schema` + `input` 是 JSON 对象 + 全部 `tool_result` 塞同一条 user 消息(拆开发送是官方标注的错误模式);OpenAI 嵌套 `function.parameters` + `arguments` 是 JSON 字符串(需二次 parse,可能非法)+ 每调用一条 `role:"tool"` 消息。流式分片:Anthropic `input_json_delta.partial_json`(块按 index 串行)vs OpenAI `delta.tool_calls[]`(按 index 路由、可交错、id/name 仅首片出现)。

### 产物(原型即决策证据)

`spikes/agent-loop/`(SwiftPM,零外部依赖,Swift 6.4 全绿):
- **AgentCore**:`LLMClient` 适配器协议(统一 StreamEvent:textDelta / thinkingDelta / toolCallStart/Delta / messageDone)+ 统一消息模型(text/image/toolCall/toolResult 块)+ `AgentLoop` actor(流式→工具执行→回传循环,历史跨轮保留,maxRounds 防失控)+ `ToolRegistry`(工具=schema+async 闭包)+ 三个实现:`AnthropicClient`(SSE 具名事件解析)、`OpenAICompatibleClient`(tool_calls 增量拼接、reasoning_content、tool_stream 可选)、`MockClient`(离线剧本)。
- **agent-cli**:`--preset glm` / `--provider mock|anthropic|openai` 驱动器,流式打印+工具调用展示。
- **测试**:5/5 通过(loop 往返/未知工具容错/轮次上限/双协议请求体断言);mock 冒烟全链路 3 轮通过。

### 留给下游

- **04 上下文打包**:截图上下文必须走视觉模型(GLM 套餐=glm-5.3-flash;或 Claude),适配器已支持 image 块(Anthropic base64 source / OpenAI image_url data URL),模型路由策略(文本轮用 5.3、含图轮用 flash)在 04 定。
- **真实 key 实测待做**:环境无 ZAI_API_KEY,命令就绪:`export ZAI_API_KEY=... && swift run agent-cli --preset glm --prompt "现在几点?读 AGENTS.md"`,以及 `--preset glm-anthropic` 验证 Anthropic 端点是否计套餐额度。
- 提供商初选:**GLM 编程套餐**(已有付费);Anthropic 官方 key 后续作为第二适配器对比(代码已就绪,换 env 即可)。

## Comments

- 2026-10-16 真机实测通过(ZAI_API_KEY,glm-5.3):
  - `--preset glm`(api.z.ai/api/coding/paas/v4,OpenAI 协议):两轮循环 + **并行工具调用**(一轮内同时 now + read_file,实测了 tool_calls 按 index 交错的拼接逻辑)+ reasoning_content 思考流 + usage 统计,全部正确。
  - `--preset glm-anthropic`(api.z.ai/api/anthropic,Anthropic 协议):完整循环通过(工具调用→结果回传→终答),证明套餐 key 也能走 Anthropic 兼容端点;该端点 usage 的 input_tokens 返回 0(网关未填),仅统计展示问题。
  - 待用户在 z.ai 控制台确认:两端点的消耗是否计入套餐积分(决定 v1 默认走哪个端点)。

- 2026-10-16 用户控制台确认:`https://open.bigmodel.cn/api/anthropic` 与 `https://open.bigmodel.cn/api/coding/paas/v4`(及其 z.ai 全球站对应端点)均计入 coding plan 积分 → **双协议任选**,计费不构成约束。v1 默认端点在写 spec 时定(倾向 OpenAI 协议 coding 端点,生态覆盖最广);中国站端点用 `--base-url` 即可切换,无需新 preset。
