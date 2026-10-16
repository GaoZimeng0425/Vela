# LLM API Tool-Use 协议事实调研(VoiceOS v1 前置)

- 调研日期:2026-10-16
- 目的:为 Swift 手写 agent loop 的 LLM 客户端(不依赖 SDK)提供 JSON 字段级协议事实,支撑「一套 Swift 协议 + 双适配器(Anthropic / OpenAI 兼容)」。
- 信源原则:仅采信官方一手文档(Anthropic/platform.claude.com、OpenAI/developers.openai.com、智谱 docs.z.ai 与 docs.bigmodel.cn),辅以官方 SDK 类型定义(openai-python)与 Azure OpenAI 官方文档交叉验证。查不到的明确标注「未查到」。
- 注意:Anthropic 文档域名已从 docs.anthropic.com 301 迁移至 platform.claude.com;OpenAI 文档从 platform.openai.com 301 迁移至 developers.openai.com。本文引用均为迁移后地址。

---

## 1. Anthropic Messages API

信源:
- API 参考(请求/响应 schema):https://platform.claude.com/docs/en/api/messages
- 流式 SSE:https://platform.claude.com/docs/en/docs/build-with-claude/streaming
- Tool use 总览:https://platform.claude.com/docs/en/docs/agents-and-tools/tool-use/overview
- 并行工具调用:https://platform.claude.com/docs/en/docs/agents-and-tools/tool-use/parallel-tool-use
- 图片输入:https://platform.claude.com/docs/en/docs/build-with-claude/vision

### 1.1 端点与请求头

```
POST https://api.anthropic.com/v1/messages
x-api-key: $ANTHROPIC_API_KEY
anthropic-version: 2023-06-01
content-type: application/json
```

### 1.2 请求体(核心字段)

必填:`model`、`max_tokens`、`messages`。`system` 是**顶层字段**(不在 messages 里)。

```json
{
  "model": "claude-sonnet-5",
  "max_tokens": 1024,
  "system": "You are a helpful assistant.",
  "tools": [
    {
      "name": "get_weather",
      "description": "Get the current weather for a given location.",
      "input_schema": {
        "type": "object",
        "properties": {
          "location": { "type": "string", "description": "City and state, e.g. San Francisco, CA" }
        },
        "required": ["location"]
      }
    }
  ],
  "tool_choice": { "type": "auto", "disable_parallel_tool_use": false },
  "messages": [
    { "role": "user", "content": "What's the weather in San Francisco?" }
  ]
}
```

字段事实:
- `tools[].name`:正则 `^[a-zA-Z0-9_-]{1,128}$`;schema 字段名是 **`input_schema`**(OpenAI 侧叫 `parameters`,见 §5)。
- `tools[].type`:可省略(custom 为默认);服务端工具(如 web_search)走 `{type: "web_search_20260209", name: ...}` 且无 `input_schema`。
- `tool_choice.type`:`"auto" | "any" | "tool" | "none"`;`type=tool` 时必须带 `name`;`disable_parallel_tool_use: true` 限制每轮最多一次工具调用。
- `system`:字符串,或 `[{type:"text", text, cache_control}]` 数组。
- `messages[].role`:`user | assistant`(参考页枚举里也出现 `system`,常规用法用顶层 `system`);连续同角色消息会被合并;以 assistant 消息结尾是 prefill。
- 其他:`stream`(bool)、`stop_sequences`、`temperature`、`thinking: {type:"enabled", budget_tokens}`、`metadata.user_id`、`cache_control`。

### 1.3 非流式响应(tool_use 往返)

响应外壳:`{id, type:"message", role:"assistant", model, content:[块数组], stop_reason, stop_sequence, usage:{input_tokens, output_tokens}}`。

工具调用时 `content` 含 `tool_use` 块,`stop_reason` 为 `"tool_use"`:

```json
{
  "id": "msg_01XFDUDYJgAACzvnptvVoYEL",
  "type": "message",
  "role": "assistant",
  "model": "claude-sonnet-5",
  "content": [
    { "type": "text", "text": "I'll check the weather for you." },
    {
      "type": "tool_use",
      "id": "toolu_01A09q90qw90lq917835lq9",
      "name": "get_weather",
      "input": { "location": "San Francisco, CA", "unit": "fahrenheit" }
    }
  ],
  "stop_reason": "tool_use",
  "stop_sequence": null,
  "usage": { "input_tokens": 400, "output_tokens": 89 }
}
```

要点:
- `tool_use.input` 是**已解析的 JSON 对象**(OpenAI 侧是 JSON 字符串,见 §5)。
- `stop_reason` 已逐字核实:`"end_turn"`、`"tool_use"`(流式示例原文);另文档提到 `max_tokens`、`stop_sequence`、`refusal`、`pause_turn` 等值——stop-reason 索引页本次抓取 404,这几个值**非本次逐字核对**,写解析器时建议对未知值做容错。

### 1.4 tool_result 拼回 messages

执行工具后,把 assistant 的原始 content 原样 append,再发一条 **user** 消息,内含 `tool_result` 块:

```json
[
  { "role": "user", "content": "What's the weather in San Francisco?" },
  { "role": "assistant", "content": [
    { "type": "text", "text": "I'll check the weather for you." },
    { "type": "tool_use", "id": "toolu_01A09q90qw90lq917835lq9", "name": "get_weather", "input": {"location": "San Francisco, CA"} }
  ]},
  { "role": "user", "content": [
    {
      "type": "tool_result",
      "tool_use_id": "toolu_01A09q90qw90lq917835lq9",
      "content": "15 degrees Celsius, partly cloudy",
      "is_error": false
    }
  ]}
]
```

- 关联键:`tool_result.tool_use_id` ↔ `tool_use.id`。
- `content` 可以是字符串,也可以是块数组(可含 text/image)。
- `is_error: true` 用于向模型报告失败。
- 官方 curl 教程模式:用 `jq` 提取 `content[] | select(.type=="tool_use")` 的 `id/name/input`,append assistant content 与 tool_result 后再次调用。

### 1.5 流式 SSE 事件序列(精确格式)

SSE 帧:`event: <类型>\ndata: <JSON>\n\n`。固定顺序:

1. `message_start` — 携带完整 Message 外壳,`content` 为空数组,`stop_reason: null`
2. 每个内容块:`content_block_start`(带 `index`)→ 1..n 个 `content_block_delta` → `content_block_stop`(同 `index`)
3. 1..n 个 `message_delta` — 顶层变化(`stop_reason` 等),`usage` **为累计值**
4. `message_stop` — 终止事件

`ping` 可出现在任意位置;`error` 事件随时可能出现(如 `overloaded_error`);官方要求对未知事件类型优雅降级。

纯文本流(官方原文):

```
event: message_start
data: {"type": "message_start", "message": {"id": "msg_1nZdL29xx5MUA1yADyHTEsnR8uuvGzszyY", "type": "message", "role": "assistant", "content": [], "model": "claude-opus-5-5", "stop_reason": null, "stop_sequence": null, "usage": {"input_tokens": 25, "output_tokens": 1}}}

event: content_block_start
data: {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}}

event: ping
data: {"type": "ping"}

event: content_block_delta
data: {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "Hello"}}

event: content_block_delta
data: {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "!"}}

event: content_block_stop
data: {"type": "content_block_stop", "index": 0}

event: message_delta
data: {"type": "message_delta", "delta": {"stop_reason": "end_turn", "stop_sequence":null}, "usage": {"output_tokens": 15}}

event: message_stop
data: {"type": "message_stop"}
```

工具调用流(官方原文,注意 `input_json_delta.partial_json` 是**JSON 文本分片**,需按字符串拼接,`content_block_stop` 后统一 parse):

```
event: content_block_start
data: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_01T1x1fJ34qAmk2tNTrN7Up6","name":"get_weather","input":{}}}

event: content_block_delta
data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":""}}

event: content_block_delta
data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"location\":"}}

event: content_block_delta
data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":" \"San"}}

event: content_block_delta
data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":" Francisc"}}

event: content_block_delta
data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"o,"}}

event: content_block_delta
data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":" CA\"}"}}

event: content_block_stop
data: {"type":"content_block_stop","index":1}

event: message_delta
data: {"type":"message_delta","delta":{"stop_reason":"tool_use","stop_sequence":null},"usage":{"output_tokens":89}}

event: message_stop
data: {"type":"message_stop"}
```

流式解析规则(Swift 实现要点):
- `content_block_start.content_block.type` 决定块的累积策略:`text` → 累积 `text_delta.text`;`tool_use` → 记录 `id`/`name`,`input:{}` 占位,累积 `input_json_delta.partial_json` 字符串。
- 首个 `partial_json` 可能是空字符串(如上例);拼接完成后整个字符串即 `input` 的 JSON 文本。
- 其他 delta 类型:`thinking_delta`(`{"type":"thinking_delta","thinking":"..."}`)、`signature_delta`(`{"type":"signature_delta","signature":"..."}`,出现在 content_block_stop 前 Thinking 块的完整性签名)。
- 官方说明:当前模型一次只吐出 input 的一个完整 key/value,分片间可能有停顿。

### 1.6 多工具并行调用

- 一个 assistant 回复可含**多个 `tool_use` 块**,`stop_reason = "tool_use"`。
- 流式下**块按 index 顺序串行完成**:前一个块的 `content_block_stop` 之后才有下一块的 `content_block_start`,delta 不跨块交错(官方文档未展示交错样例,Web search 官方示例中各块按序完成;唯一例外是 fallback 块只有 start/stop 无 delta)。
- 结果拼回(官方并行工具调用页,**逐字规则**):每个 `tool_use` 必须对应一个 `tool_result`,**全部放进同一条 user 消息**,且 `tool_result` 块要放在该消息里任何文本块**之前**:

```json
{ "role": "user", "content": [
  { "type": "tool_result", "tool_use_id": "toolu_01...", "content": "15 degrees, sunny" },
  { "type": "tool_result", "tool_use_id": "toolu_02...", "content": "20 degrees, cloudy" }
]}
```

- 拆成多条 user 消息是官方明确标注的**错误模式**(会让模型学会避免并行)。
- 未执行的调用也要回 `tool_result`:`{ "type": "tool_result", "tool_use_id": "toolu_02", "is_error": true, "content": "Not executed: ..." }`。

### 1.7 curl 级示例(非流式)

```bash
curl https://api.anthropic.com/v1/messages \
  -H "x-api-key: $ANTHROPIC_API_KEY" \
  -H "anthropic-version: 2023-06-01" \
  -H "content-type: application/json" \
  -d '{
    "model": "claude-sonnet-5",
    "max_tokens": 1024,
    "tools": [{
      "name": "get_weather",
      "description": "Get the current weather for a given location.",
      "input_schema": {
        "type": "object",
        "properties": {"location": {"type": "string"}},
        "required": ["location"]
      }
    }],
    "messages": [{"role": "user", "content": "What is the weather in SF?"}]
  }'
```

流式:同一请求体加 `"stream": true`,`curl -N` 即可看到 §1.5 的 SSE 序列。

---

## 2. OpenAI 兼容 chat/completions

信源:
- Chat Completions API 参考(tools/tool_choice/finish_reason/stream_options/图片 content parts):https://developers.openai.com/api/docs/api-reference/chat/create
- Function calling 指南(行为规则、parallel_tool_calls):https://developers.openai.com/api/docs/guides/function-calling
- 流式 chunk schema(官方 openai-python 类型定义,一手):https://github.com/openai/openai-python/blob/main/src/openai/types/chat/chat_completion_chunk.py
- Azure OpenAI 官方 function calling 文档(交叉验证并行行为):https://learn.microsoft.com/en-us/azure/ai-services/openai/how-to/function-calling

### 2.1 端点与请求头

```
POST https://api.openai.com/v1/chat/completions
Authorization: Bearer $OPENAI_API_KEY
content-type: application/json
```

### 2.2 请求体(tools / tool_choice)

```json
{
  "model": "gpt-5",
  "messages": [
    { "role": "user", "content": "What is the weather like in Boston today?" }
  ],
  "tools": [
    {
      "type": "function",
      "function": {
        "name": "get_current_weather",
        "description": "Get the current weather in a given location",
        "parameters": {
          "type": "object",
          "properties": {
            "location": { "type": "string", "description": "The city and state, e.g. San Francisco, CA" },
            "unit": { "type": "string", "enum": ["celsius", "fahrenheit"] }
          },
          "required": ["location"]
        }
      }
    }
  ],
  "tool_choice": "auto",
  "parallel_tool_calls": true
}
```

字段事实:
- 工具定义是**嵌套的**:`{"type":"function","function":{name, description, parameters, strict?}}`。`name` 规则 `a-zA-Z0-9_-`,最长 64 字符。
- `tool_choice`:`"none" | "auto" | "required"` 或强制指定 `{"type":"function","function":{"name":"my_func"}}`。默认:无 tools 时 none,有 tools 时 auto。
- `parallel_tool_calls`:bool,控制并行函数调用开关(注意方向:OpenAI 是「关」,Anthropic 是 `disable_parallel_tool_use`「禁」,语义相反)。
- `strict: true` 启用严格 schema 遵循(仅支持 JSON Schema 子集)。

### 2.3 非流式响应(官方原文)

```json
{
  "id": "chatcmpl-abc123",
  "object": "chat.completion",
  "created": 1699896916,
  "model": "gpt-6-astra",
  "choices": [
    {
      "index": 0,
      "message": {
        "role": "assistant",
        "content": null,
        "tool_calls": [
          {
            "id": "call_abc123",
            "type": "function",
            "function": {
              "name": "get_current_weather",
              "arguments": "{\n\"location\": \"Boston, MA\"\n}"
            }
          }
        ]
      },
      "logprobs": null,
      "finish_reason": "tool_calls"
    }
  ],
  "usage": { "prompt_tokens": 82, "completion_tokens": 17, "total_tokens": 99 }
}
```

要点:
- `tool_calls[].function.arguments` 是 **JSON 字符串**(需要再 parse 一次);官方明确警告模型不总是产出合法 JSON,执行前要校验。
- `finish_reason` 枚举(官方 SDK 类型定义):`"stop" | "length" | "tool_calls" | "content_filter" | "function_call"(废弃)`;工具调用时为 `"tool_calls"`。
- 并行调用:一条 message 的 `tool_calls` 数组含多个元素(Azure 官方示例实测输出 3~6 个并行 `call_*`);每个有独立 `id`。

### 2.4 tool 结果拼回(role: "tool" 消息)

```json
[
  { "role": "user", "content": "Weather in Boston?" },
  { "role": "assistant", "content": null, "tool_calls": [
    { "id": "call_abc123", "type": "function",
      "function": { "name": "get_current_weather", "arguments": "{\"location\": \"Boston, MA\"}" } }
  ]},
  { "role": "tool", "tool_call_id": "call_abc123", "content": "{\"temp_c\": 12}" }
]
```

- 关联键:`tool_call_id` ↔ `tool_calls[].id`。
- **每个工具调用一条 `role:"tool"` 消息**(与 Anthropic「全部塞进一条 user 消息」不同);`content` 只能是文本(字符串或 text parts)。
- assistant 的 tool_calls 消息要原样保留在历史中再发下一轮。

### 2.5 流式:tool_calls 增量拼接规则

chunk 对象 schema(官方 openai-python 类型定义,一手):
- `ChatCompletionChunk`: `{id, object: "chat.completion.chunk", created, model, choices[], usage?}`;所有 chunk 的 `id`/`created` 相同。
- `choices[].delta` 中 `tool_calls[]` 元素类型 `ChoiceDeltaToolCall`:**`index: int` 必填**(无默认值);`id`、`type`(仅 `"function"`)、`function` 均可选。
- `function` 为 `ChoiceDeltaToolCallFunction`: `{arguments?: string, name?: string}`。

拼接规则(官方 SDK 类型 + OpenAI 社区多方核验的行为;OpenAI 官方参考页**未提供逐字 chunk 示例**,标注如下例为按官方 schema 构造的代表序列):

1. 某工具调用的**第一个分片**带 `index` + `id` + `type` + `function.name`(arguments 常为空串);
2. 后续同 `index` 分片只带 `function.arguments` 文本片段,按字符串追加;
3. 多个并行工具调用靠 `index` 路由(0、1、2…),不同 index 的分片可能在流中交错出现;
4. 结束:`finish_reason: "tool_calls"` 的 chunk 到达后停止拼接,统一 parse 各 arguments;
5. `stream_options: {"include_usage": true}` 时,`data: [DONE]` **之前**会多一个 chunk:其 `choices` **恒为空数组**、`usage` 为全量统计(SDK 类型注明:其余 chunk 的 usage 为 null);流被中断则该 chunk 可能收不到。

代表性 chunk 序列(按官方 schema 构造,非官方逐字抄录):

```
data: {"id":"chatcmpl-x1","object":"chat.completion.chunk","created":1699896917,"model":"gpt-5",
  "choices":[{"index":0,"delta":{"role":"assistant","content":null,
    "tool_calls":[{"index":0,"id":"call_abc123","type":"function",
      "function":{"name":"get_current_weather","arguments":""}}]},
  "finish_reason":null}]}

data: {"id":"chatcmpl-x1","object":"chat.completion.chunk","created":1699896917,"model":"gpt-5",
  "choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"lo"}}]},
  "finish_reason":null}]}

data: {"id":"chatcmpl-x1","object":"chat.completion.chunk","created":1699896917,"model":"gpt-5",
  "choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"cation\": \"Boston\"}"}}]},
  "finish_reason":null}]}

data: {"id":"chatcmpl-x1","object":"chat.completion.chunk","created":1699896917,"model":"gpt-5",
  "choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}

data: {"id":"chatcmpl-x1","object":"chat.completion.chunk","created":1699896917,"model":"gpt-5",
  "choices":[],"usage":{"prompt_tokens":82,"completion_tokens":17,"total_tokens":99}}

data: [DONE]
```

Swift 实现要点:按 `index` 维护 `[(id, name, argumentsBuffer)]` 字典;`id`/`name` 只在首片出现就覆盖写入;`arguments` 永远追加;收到 `finish_reason=="tool_calls"` 后逐个 JSONDecoder parse。GLM 兼容端点还需处理 `delta.reasoning_content`(思考文本)分片,同法追加。

### 2.6 curl 级示例

非流式:

```bash
curl https://api.openai.com/v1/chat/completions \
  -H "Authorization: Bearer $OPENAI_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "gpt-5",
    "messages": [{"role":"user","content":"What is the weather like in Boston today?"}],
    "tools": [{
      "type": "function",
      "function": {
        "name": "get_current_weather",
        "description": "Get the current weather in a given location",
        "parameters": {
          "type": "object",
          "properties": {"location": {"type":"string"}},
          "required": ["location"]
        }
      }
    }],
    "tool_choice": "auto"
  }'
```

流式:同体加 `"stream": true, "stream_options": {"include_usage": true}`。

---

## 3. 智谱 GLM / z.ai(重点)

信源:
- z.ai 文档索引:https://docs.z.ai/llms.txt
- GLM-5.3 模型页:https://docs.z.ai/guides/llm/glm-5.3
- GLM-5.3-Flash(VLM)页:https://docs.z.ai/guides/vlm/glm-5.3-flash
- Chat Completions API 参考:https://docs.z.ai/api-reference/llm/chat-completion
- Function calling 指南:https://docs.z.ai/guides/capabilities/function-calling
- Tool 流式:https://docs.z.ai/guides/capabilities/stream-tool
- Coding Plan(devpack)概览:https://docs.z.ai/devpack/overview
- 快速开始:https://docs.z.ai/devpack/quick-start
- Claude Code 配置:https://docs.z.ai/devpack/tool/claude
- 套餐模型说明:https://docs.z.ai/devpack/latest-model
- FAQ:https://docs.z.ai/devpack/faq
- 中国站模型总览:https://docs.bigmodel.cn/cn/guide/start/model-overview
- 中国站 Claude(Anthropic 兼容)接入:https://docs.bigmodel.cn/cn/guide/develop/claude/introduction
- 中国站对话补全 API 参考:https://docs.bigmodel.cn/api-reference/模型-api/对话补全
- 中国站编程套餐:https://docs.bigmodel.cn/cn/coding-plan/overview 、/quick-start

### 3.1 端点全景(两站,官方逐字)

| 协议 | 全球站 z.ai | 中国站 bigmodel.cn |
|---|---|---|
| OpenAI Chat Completions(按量付费) | `https://api.z.ai/api/paas/v4`(完整路径 `/chat/completions`) | `https://open.bigmodel.cn/api/paas/v4/chat/completions` |
| OpenAI Chat Completions(**编程套餐专用**) | `https://api.z.ai/api/coding/paas/v4` | `https://open.bigmodel.cn/api/coding/paas/v4` |
| OpenAI Responses 协议 | `https://api.z.ai/api/v1` | `https://open.bigmodel.cn/api/v1` |
| **Anthropic 兼容(Messages)** | `https://api.z.ai/api/anthropic` | `https://open.bigmodel.cn/api/anthropic` |

鉴权:
- OpenAI 兼容端点:`Authorization: Bearer <API_KEY>`(中国站 API 参考的 securitySchemes 为 `http bearer`)。
- Anthropic 兼容端点:中国站文档示例用 Anthropic SDK 的 `api_key`(即 `x-api-key` 头,`export ANTHROPIC_API_KEY=...`);全球站 Claude Code 配置用 `ANTHROPIC_AUTH_TOKEN`(Claude Code 对该变量发送 `Authorization: Bearer`)。**官方文档未逐字说明端点同时接受哪种头**,建议双适配器都先按 Anthropic 原生(`x-api-key`)实现、失败再试 Bearer(标注:此点未在官方文档核实)。

### 3.2 GLM 编程套餐(Coding Plan / devpack)

- 档位:Lite / Pro / Max;官方页面标价「$18/月起」,各档具体价格本次未在文档页查到(标注:未查到)。
- 积分限额(两站一致,官方逐字):
  - Lite:每 5 小时 2,000 / 每周 10,000
  - Pro:每 5 小时 12,000 / 每周 60,000
  - Max:每 5 小时 28,000 / 每周 140,000
  - 5 小时额度为「消耗后 5 小时刷新」;周额度自下单起 7 天周期。
- 计费公式:`用量积分 = (输入 tokens × 输入系数 + 缓存输入 × 缓存系数 + 输出 tokens × 输出系数) / 10000`。系数:GLM-5.3 = 6.9 / 1.7 / 24;GLM-5.3-Flash = 2.3 / 0.56 / 8;MCP(联网搜索、网页读取、Zread)每次按输出系数 1.2 计。
- 非高峰半价(消耗 50% 积分);高峰定义为周一至周五 14:00–18:00(UTC+8)。
- **可用模型(FAQ 逐字):"Only the following two models can be called: GLM-5.3, GLM-5.3-Flash"**;调用 GLM-5.2/GLM-5.1 自动切换到 GLM-5.3,调用 GLM-5-Turbo/GLM-4.7 自动切换到 GLM-5.3-Flash(中国站套餐页)。
- 套餐 key 与普通 API key 关系:套餐「仅限官方支持的指定工具与产品环境中使用」,FAQ 明确 "API calls outside the plan are not available"——即**编程套餐 key 不能当按量付费 API key 用**(额度耗尽不扣账户余额);团队套餐 key 与平台其他 key 不通用。报错 1113(Insufficient Balance)常因用了不支持的工具/端点/模型而非真欠费。
- **限速**:官方未公开编程套餐的 RPM/TPM/并发数字;z.ai 的 rate-limit 文档页直接 307 跳转到登录后的控制台页(https://z.ai/manage-apikey/rate-limits)。文档只描述高负载时「动态排队、限流等公平使用策略」。→ **具体限速数值:未查到**。
- ⚠️ 官方文档存在一处张力,如实记录:GLM-5.3 模型页原文 "If you have previously subscribed to a GLM Coding Plan, including an expired subscription, you can currently access the model API only through the OpenAI Chat Completion-compatible protocol."(曾订阅过套餐——含已过期——目前只能走 OpenAI Chat Completion 协议访问该模型 API);但 devpack FAQ 与 Claude Code 配置页又明确给出 Anthropic 端点给 Claude Code 用。合理解释:前者说的是 `api.z.ai/api/paas/v4`(按量平台)对套餐绑定账号的限制,后者是套餐专用端点。**给 VoiceOS 的落地建议:编程套餐 key 走 `api.z.ai/api/coding/paas/v4`(OpenAI 协议)最稳;Anthropic 端点是否计套餐额度以实测为准。**

### 3.3 当前旗舰模型与能力

GLM-5.3(旗舰,编码/Agentic):
- 模型名:`glm-5.3`;上下文 **1M** tokens,最大输出 **128K**。
- **纯文本输入**(官方原文 "GLM-5.3 currently supports text-only inputs")——截图理解要用 Flash(见下)。
- Function calling 支持;thinking 恒开(`thinking.type` 只接受 `"enabled"`,不支持关闭),`reasoning_effort: low|high|max`(默认 max)。
- 流式输出、上下文缓存、结构化 JSON 输出均支持。

GLM-5.3-Flash / FlashX(多模态编码模型):
- 模型名:`glm-5.3-flash`、`glm-5.3-flashx`(另见 `glm-5.3-flash[1m]` 形式用于 Claude Code 的模型覆盖,配合 `CLAUDE_CODE_AUTO_COMPACT_WINDOW=1000000`)。
- 320B 参数/18B 激活;上下文 **1M**,最大输出 128K;FlashX 约 200 tokens/s。
- 输入模态:**Video / Image / Text / File**(截图理解可用);输出纯文本。
- Function calling、流式、缓存、结构化输出、thinking(恒开)均支持;套餐内额度是 GLM-5.3 的 3 倍;FlashX 暂未进编程套餐。
- 编程套餐里的视觉方案:官方 vision MCP server(中国站页面还引用 GLM-4.6V 为「旗舰视觉推理模型」)。

GLM-4.6 / GLM-5 系列(中国站按量平台仍提供):
- GLM-4.6:200K 上下文 / 128K 输出,「擅长高级编码、复杂推理与工具调用」。
- GLM-5:200K / 128K;GLM-5-Turbo:200K / 128K;GLM-4.5-Air(X):128K / 96K。
- 视觉:GLM-4.6V(128K / 32K,原生支持工具调用)、GLM-5V-Turbo、GLM-4.1V-Thinking-Flash(免费)等。
- **编程套餐内这些名字不可直接调**(自动路由,见 §3.2)。

### 3.4 GLM 的 tool-use 协议差异(相对 OpenAI 原生)

- tools/tool_choice/`tool_calls`/`role:"tool"` 消息:**与 OpenAI Chat Completions 同构**(z.ai function calling 指南即用 OpenAI 形状)。
- `tool_choice`:**仅支持 `"auto"`**(z.ai 与 bigmodel.cn API 参考均逐字写明「默认 auto 且仅支持 auto」)。→ 双适配器里 GLM 侧不能发 `required`/命名强制。
- `tool_stream`:GLM 特有布尔参数(文本模型,默认 **false**)——不开它,流式下工具调用可能整段缓冲后一次下发;开了才有 §2.5 式的分片增量。z.ai 文档的官方累积代码与 §2.5 规则一致(按 `index` 建槽、`arguments` 追加)。
- `thinking`:GLM 特有 `{type: "enabled"|"disabled", clear_thinking: bool}`(默认 enabled;GLM-5.3/5.3-Flash 恒 enabled);流式时思考文本走 `delta.reasoning_content` 字段(OpenAI 原生无此字段)。
- `tools` 上限 128 个函数;响应字段同 OpenAI(`choices[].message.tool_calls[].function.arguments` 为 JSON 字符串)。
- 图片输入限制(GLM,区别于 OpenAI):jpg/png/jpeg,**<5MB,≤6000×6000 像素**。

---

## 4. 多模态(图片)输入格式

### 4.1 Anthropic(content 块式)

base64(官方原文):

```json
{ "role": "user", "content": [
  { "type": "image",
    "source": { "type": "base64", "media_type": "image/jpeg", "data": "$BASE64_IMAGE_DATA" } },
  { "type": "text", "text": "Describe this image." }
]}
```

URL:`{"type":"image","source":{"type":"url","url":"https://.../vision-example.jpg"}}`;另有 Files API 的 `{"type":"file","file_id":"..."}`。
限制:JPEG/PNG/GIF/WebP(GIF 动图只取首帧);≤8000×8000 px;API 侧 ≤10MB;计费按 28×28 像素视觉 token(⌈w/28⌉×⌈h/28⌉)。

### 4.2 OpenAI 兼容(content parts 式,官方参考逐字)

```json
{ "role": "user", "content": [
  { "type": "text", "text": "What is in this image?" },
  { "type": "image_url", "image_url": { "url": "https://example.com/photo.jpg" } }
]}
```

- `image_url.url`:**https 链接或 base64 data URL(`data:image/jpeg;base64,...`)同一字段**;
- `image_url.detail`:`"auto" | "low" | "high" | "original"`(可选)。
- GLM 完全同构(image_url 形状),但受 §3.4 的格式/尺寸限制,且必须选视觉模型(glm-5.3-flash / GLM-4.6V 等)。

Swift 双适配器含义:图片统一建模为 `(mediaType, bytes | url)`,Anthropic 适配器展开为 `image.source(base64/url)`,OpenAI 兼容适配器展开为 `image_url.url`(bytes 时编成 data URL)。

---

## 5. 差异速查表(tool-use 全往返)

| 维度 | Anthropic Messages | OpenAI 兼容 chat/completions |
|---|---|---|
| 端点 | `POST /v1/messages` | `POST /v1/chat/completions`(GLM:`/api/paas/v4/chat/completions` 等,见 §3.1) |
| 鉴权头 | `x-api-key` + `anthropic-version: 2023-06-01` | `Authorization: Bearer` |
| 系统提示 | 顶层 `system` 字段 | `messages[0] = {role:"system"}` |
| 工具定义形状 | 扁平:`{name, description, input_schema}` | 嵌套:`{type:"function", function:{name, description, parameters}}` |
| tool_choice 形状 | 对象 `{type:"auto"/"any"/"tool"/"none", name?, disable_parallel_tool_use?}` | 字符串 `"auto"/"required"/"none"` 或 `{type:"function",function:{name}}`;GLM 仅 `"auto"` |
| 并行开关方向 | `disable_parallel_tool_use:true` = 禁并行 | `parallel_tool_calls:false` = 禁并行;GLM 未见此参数文档 |
| 助手侧工具调用载体 | `content[]` 中的 `tool_use` 块 | `message.tool_calls[]` 数组(`content` 为 null) |
| 调用 id 前缀 | `toolu_...` | `call_...` |
| 参数载体 | `tool_use.input` = **JSON 对象** | `function.arguments` = **JSON 字符串**(需二次 parse,可能非法) |
| 结果消息 | 下一条 **user** 消息内 `tool_result` 块(`tool_use_id`) | 独立 `{role:"tool", tool_call_id, content}` 消息,**每调用一条** |
| 多工具结果打包 | **全部 tool_result 塞同一条 user 消息**(置于文本块前),拆开发送是官方标注的错误模式 | N 个 tool 消息依次 append |
| 错误信号 | `tool_result.is_error: true` | 无专用字段,写进 tool content 文本 |
| 终止信号 | `stop_reason: "tool_use"` | `finish_reason: "tool_calls"` |
| 流式框架 | 具名事件:`event: message_start / content_block_start / content_block_delta / content_block_stop / message_delta / message_stop`(+ping/error) | 仅 `data: {chunk}` + 结尾 `data: [DONE]` |
| 流式文本增量 | `delta.type="text_delta"` 的 `delta.text` | `choices[].delta.content` |
| 流式工具参数增量 | `delta.type="input_json_delta"` 的 `delta.partial_json`(JSON 文本分片,块内不与其他块交错) | `delta.tool_calls[]`(按 `index` 路由;`id`/`name` 仅首片,`arguments` 分片追加;可多 index 交错);GLM 需 `tool_stream:true` |
| 思考流 | `thinking_delta` + `signature_delta` 块 | 无(GLM 走 `delta.reasoning_content`) |
| 流式 usage | `message_start.usage`(input)+ `message_delta.usage`(**累计**) | 需 `stream_options:{include_usage:true}`;`[DONE]` 前一个 `choices:[]` chunk 携带全量 usage |
| 流式中断容错 | `error` 事件随时可来;未知事件类型要忽略 | usage chunk 可能收不到 |
| 图片输入 | `image` 块 + `source{type: base64/url/file}` | `image_url.url`(https 或 data URL)+ `detail` |

Swift 统一协议层建议(基于上表):内部模型用「块数组」(text / toolCall{id,name,argumentsJSONString} / toolResult{id,content,isError} / image),适配器层各自展平/重组;工具定义内部存 JSON Schema,两个方向分别序列化为 `input_schema` / `function.parameters`;流式增量统一为 `.text(String)` / `.toolArgumentsFragment(index, String)` / `.finish(reason)` 三个事件。

---

## 6. 信源清单(全部访问于 2026-10-16)

Anthropic(域名已迁移,docs.anthropic.com → platform.claude.com 301):
1. Messages API 参考:https://platform.claude.com/docs/en/api/messages
2. Streaming(SSE 事件与 input_json_delta 原文):https://platform.claude.com/docs/en/docs/build-with-claude/streaming
3. Tool use overview:https://platform.claude.com/docs/en/docs/agents-and-tools/tool-use/overview
4. Parallel tool use:https://platform.claude.com/docs/en/docs/agents-and-tools/tool-use/parallel-tool-use
5. Vision(图片输入):https://platform.claude.com/docs/en/docs/build-with-claude/vision

OpenAI(域名已迁移,platform.openai.com → developers.openai.com 301):
6. Chat Completions create 参考:https://developers.openai.com/api/docs/api-reference/chat/create
7. Function calling 指南:https://developers.openai.com/api/docs/guides/function-calling
8. openai-python ChatCompletionChunk 类型(流式 chunk 一手 schema):https://github.com/openai/openai-python/blob/main/src/openai/types/chat/chat_completion_chunk.py
9. (交叉验证)Azure OpenAI function calling:https://learn.microsoft.com/en-us/azure/ai-services/openai/how-to/function-calling

智谱 GLM / z.ai:
10. z.ai 文档索引:https://docs.z.ai/llms.txt
11. GLM-5.3:https://docs.z.ai/guides/llm/glm-5.3
12. GLM-5.3-Flash / FlashX:https://docs.z.ai/guides/vlm/glm-5.3-flash
13. z.ai Chat Completions 参考:https://docs.z.ai/api-reference/llm/chat-completion
14. z.ai Function calling:https://docs.z.ai/guides/capabilities/function-calling
15. z.ai Tool 流式(tool_stream):https://docs.z.ai/guides/capabilities/stream-tool
16. Coding Plan 概览:https://docs.z.ai/devpack/overview
17. Coding Plan 快速开始:https://docs.z.ai/devpack/quick-start
18. Claude Code 配置:https://docs.z.ai/devpack/tool/claude
19. 套餐模型:https://docs.z.ai/devpack/latest-model
20. devpack FAQ:https://docs.z.ai/devpack/faq
21. 中国站模型总览:https://docs.bigmodel.cn/cn/guide/start/model-overview
22. 中国站 Anthropic 兼容接入:https://docs.bigmodel.cn/cn/guide/develop/claude/introduction
23. 中国站对话补全参考:https://docs.bigmodel.cn/api-reference/模型-api/对话补全
24. 中国站编程套餐:https://docs.bigmodel.cn/cn/coding-plan/overview 、https://docs.bigmodel.cn/cn/coding-plan/quick-start

社区/辅助(仅用于流式行为交叉验证,非协议事实唯一来源):
25. OpenAI Community「Streaming with tools – missing tool id, name」:https://community.openai.com/t/streaming-with-tools-missing-tool-id-name/997791
26. vLLM 对 OpenAI 行为的对齐 issue:https://github.com/vllm-project/vllm/issues/18412

## 7. 未查到 / 存疑清单

- Anthropic `stop_reason` 完整枚举页(404):`end_turn` / `tool_use` 已逐字核实,`max_tokens` / `stop_sequence` / `refusal` / `pause_turn` 未经本次逐字核对。
- OpenAI 官方参考未提供流式 tool_calls 的逐字 chunk 示例(§2.5 示例为按官方 SDK schema 构造并经社区/vLLM 行为交叉验证)。
- GLM 编程套餐各档具体价格(文档仅「$18/月起」)与 RPM/TPM/并发限速数字(文档页跳转登录控制台)。
- z.ai Anthropic 兼容端点接受的鉴权头(`x-api-key` vs `Authorization: Bearer`)未逐字核实。
- GLM-5.3 模型页「套餐订阅者只能经 OpenAI Chat Completion 协议访问」与 devpack 文档给出的 Anthropic 端点配置之间存在表述张力,建议实测(§3.2)。
