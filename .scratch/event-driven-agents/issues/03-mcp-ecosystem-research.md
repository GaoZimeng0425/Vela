# 03: MCP Swift 生态调研

Type: research
Status: resolved

## Answer(2026-10-23,调研完成,文档 research/03-mcp-ecosystem.md)

**硬结论:**

1. **客户端只有官方 modelcontextprotocol/swift-sdk 一个成熟选项**(0.12.1,与 Apple 协作维护,macOS 13+ / Swift 6 兼容);第三方不成熟,不备选。
2. **swift-sdk 不管子进程**:StdioTransport 只接收现成 FileDescriptor——spawn server、交叉管道、崩溃重启、超时、stderr 收集全要 Vela 自建(Foundation Process),这是桥接层**最大的一块自建工程**(社区 issue #58 已定型该模式)。
3. **桥接是纯装饰器**:MCP 工具以 `mcp:<server>/<tool>` 前缀进 ToolRegistry,JSONValue 参数天然往返,`GatedExecutor` 零改动即可门控。
4. **唯一实质错配**:MCP 富 JSON Schema `inputSchema` 投影到 Vela 平面 ToolParam(string/number)的策略——留给「写规格」票拍板。
5. **server 自报注解不可信**(readOnlyHint 等规范明言仅供参考;普及度不均:filesystem 14/15 带注解、fetch 带、github 零)→ 安全票据此定:MCP 工具风险分级不能依赖注解,只能当降档参考信号。

**事实勘误**:fetch 参考实现是 Python/uvx(README 称 TS 系讹传);github 参考版已归档,现行是 GitHub 官方 Go server。

## Question

把 MCP 引入 Vela 的技术事实摸清(用户已定:先调研生态,不预设 server):

- Swift 侧 MCP 客户端(stdio transport)的成熟选项与活跃度:官方 swift-sdk 及第三方;macOS app 内嵌的工程代价(SwiftPM 引入/进程管理)。
- **桥接形态**:MCP server 的 tools/list → Vela `ToolSpec` 的翻译(JSON Schema → 现有 schema 形态)、tool call 经 `GatedExecutor` 门控的接法(MCP 工具怎么标 risk/进规则表)。
- 常用 server(GitHub / 文件系统 / fetch 搜索类)在 mac 上经 Swift 客户端实际可挂性。
- 顺带评估:Vela 反向作 MCP server(把自己的能力暴露给 ZCode/Claude 等)的额外代价——只估不展开。
- 产物:调研文档进 `.scratch/event-driven-agents/research/`,给「安全与放行」「写规格」两张票喂事实。
