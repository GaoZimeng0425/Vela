# 02: AgentProfile——多 agent 的定义与配给

Type: grilling
Status: resolved

## Answer(2026-10-23,用户拍板)

**四项决策:**

1. **预置内建 + 用户 JSON**:预置 agent 内建 app(开箱即用);用户自建 = 放一份 JSON 到 `~/Library/Application Support/Vela/Agents/`,改文件即生效;设置 UI 进雾区后补。
2. **首批预置三个**:通用助手(全工具,热键默认 + 事件兜底)、电脑操控专精(观察/点击/输入/快捷键类工具全集 + 长流程操控 prompt)、无人值守巡检(读写 + 通知类工具,默认接无人值守事件,不带高危动作)。
3. **skill = markdown 指令文档**:领域知识/流程/风格约定,挂到 agent 上即注入其 system prompt;可执行能力不新造,交给已有 run_script。多 agent 可共用同一 skill。
4. **声明式订阅 + 兜底**:agent 定义里声明订阅哪些事件(source/type 匹配),总线按声明分发;无人认领的事件落给通用助手。

**勘误(2026-10-23)**:决策 4「无人认领落通用助手兜底」作废 → 无人认领=只记录不唤醒(准入标准被兜底会架空);通用助手仍是热键默认 agent,但不是事件兜底。

**技术起草(随 spec 细化):**

- `AgentProfile` 字段草案:`{ id, name, systemPrompt, tools: [String] (白名单,"*"=全部), skills: [String] (skill 名引用), mcpServers: [String], subscriptions: [{source, type?}], replyChannel: 通知|浮窗|静默|日志, hotkeyDefault: Bool }`——Codable,热键会话按 `hotkeyDefault` 或用户选择落 agent。
- 白名单机制:ToolRegistry 全集按 profile 过滤后注入该 agent 的执行器(MCP 工具以 `mcp:<server>/<tool>` 前缀同池过滤)。
- skill 装载:`~/Library/Application Support/Vela/Skills/*.md`,front-matter 带名字/描述,profile 按名引用;启动扫描 + 文件变更重载(事件源本身就监听这个目录,吃自己的狗粮)。
- 路由:事件到达 → 收集所有声明匹配的 agent → 多个匹配时的消歧(默认第一个声明者;精确 type 优先于通配)——细则进 spec。
Blocked by: 01

## Question

「不同 agent 处理不同事务、配不同工具/skill/MCP」的载体怎么定义?

- **定义形态**:agent = 一份配置(文件/设置 UI 可编辑)?字段有哪些(名字/system prompt/工具白名单/MCP 挂载/回复通道/触发绑定)。
- **首批预置**:按事务分工的本机 agent 预置哪几个(候选:通用助手/电脑操控/写码/写作…各有 prompt 与工具子集),默认热键会话归谁。
- **工具配给机制**:ToolRegistry 全集 → 按 profile 子集注入的白名单机制;工具命名与归属。
- **skill 载体**:用户说的「skill」在 Vela 里是什么——prompt 片段?随 profile 加载的指令文档?可执行脚本?定一个可扩展的最小形态。
- **事件 → agent 路由**:事件怎么找到该给哪个 agent(显式绑定/按源分发/模型自选)。
