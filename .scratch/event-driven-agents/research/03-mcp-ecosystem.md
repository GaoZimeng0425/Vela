# 03 调研:MCP Swift 生态

调研票:`.scratch/event-driven-agents/issues/03-mcp-ecosystem-research.md`
日期:2026-10-23。方法:文献与源码取证(README/规范/schema/issue/论坛),**非本机实测**——凡标「证据」均为公开来源,未验证的明确说查不到。

---

## 1. Swift 侧 MCP 客户端选项

### 1.1 官方 [modelcontextprotocol/swift-sdk](https://github.com/modelcontextprotocol/swift-sdk)

| 维度 | 事实 | 来源 |
|---|---|---|
| 版本 | 最新 **0.12.1**(2026-05-07);近期节奏 0.11.0(2026-02)→0.12.0(2026-03)→0.12.1(2026-05) | [Releases](https://github.com/modelcontextprotocol/swift-sdk/releases) |
| 状态 | 官方仓库主页标注 "Maintained in collaboration with Apple";~1.5k stars。pre-1.0,**README 明言 0.X.0 minor 可能带破坏性变更**(0.12.0 的 OAuth 重写即是实例) | [repo](https://github.com/modelcontextprotocol/swift-sdk) |
| 规范目标 | 实现 **2025-11-25** 版规范;最新规范已是 **2026-07-28**(以 `server/discover` 免握手发现取代 initialize 生命周期)——SDK 落后一个修订版,但参考 server 双纪元兼容(见 §5) | [README](https://github.com/modelcontextprotocol/swift-sdk);[llms.txt 版本列表](https://modelcontextprotocol.io/llms.txt);filesystem server 源码头注释 |
| 要求 | Swift 6.0+(Xcode 16+);**macOS 13+**(还有 iOS 16+/visionOS 等、Linux)。Vela 是 macOS 27,无压力 | [README Platform Availability](https://github.com/modelcontextprotocol/swift-sdk#platform-availability) |
| 传输 | `StdioTransport`(stdio 子进程)、`HTTPClientTransport`(Streamable HTTP,可选 SSE)、`InMemoryTransport`(测试)、`NetworkTransport`(TCP/UDP,Apple 平台);自定义传输实现 `Transport` 协议即可 | README Transports 表 |
| 并发 | `Client`/`Server`/transports 均为 **actor**;0.10.2 起全项目 strict concurrency;0.12.0 修了 NetworkTransport 主隔离竞态 | [Releases](https://github.com/modelcontextprotocol/swift-sdk/releases) |
| 许可 | Apache-2.0(存量 MIT) | README License |
| SwiftPM | `.package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "0.11.0")`,product 名 `MCP`(`import MCP`) | README Installation |

### 1.2 客户端 API 面(0.12.1 / main 源码核实)

```swift
let client = Client(name: "Vela", version: "1.0")
let (tools, nextCursor) = try await client.listTools()          // -> ([Tool], String?)
let (content, isError) = try await client.callTool(
    name: "read_file",
    arguments: ["path": .string("/tmp/a.txt")]                  // [String: Value]?,任意 JSON
)                                                                // -> ([Tool.Content], Bool?)
try await client.disconnect()
```

Swift `Tool` 类型(`Sources/MCP/Server/Tools.swift`):`name: String`、`title/description: String?`、`inputSchema: Value`(**非类型化 JSON Schema,SDK 不建模 schema**)、`outputSchema: Value?`、`annotations: Tool.Annotations`(`readOnlyHint/destructiveHint/idempotentHint/openWorldHint` 全是 `Bool?`)。
`Tool.Content` 是枚举:`.text/.image/.audio/.resource/.resourceLink`;`CallToolResult` 含 `structuredContent: Value?` 与 `isError: Bool?`。
来源:[Client.swift](https://github.com/modelcontextprotocol/swift-sdk/blob/main/Sources/MCP/Client/Client.swift)、[Tools.swift](https://github.com/modelcontextprotocol/swift-sdk/blob/main/Sources/MCP/Server/Tools.swift)(0.12.1 tag 同形)。

### 1.3 第三方替代

| 选项 | 定位 | 判断 |
|---|---|---|
| [Cocoanetics/SwiftMCP](https://github.com/Cocoanetics/SwiftMCP) | `@MCPServer/@MCPTool` 宏路线,主打**用 Swift 写 server**;客户端侧有 MCPServerProxy(SSE/TCP+Bonjour)与代理生成器。164 stars,无 tag 发布 | server 宏思路值得借鉴,不当客户端依赖 |
| [sebsto/agentkit](https://github.com/sebsto/agentkit)(前 mcpserverkit) | Bedrock agent 框架,附带 `MCPClient(command:)` 封装与 `mcpServers` JSON 配置解析 | 10 stars、绑定 AWS 思路;只作 prior art 参考 |
| [MacPaw/mcp-swift-sdk](https://github.com/MacPaw/mcp-swift-sdk) | 官方仓库的 fork(1 star) | 非独立选项 |

**结论:客户端选官方 swift-sdk,没有第二个成熟候选。** 唯一第三方有意义的贡献是「spawn 子进程 + mcpServers 配置形态」这层糖(见下),Vela 自己写并不难。

---

## 2. macOS app 内嵌的工程代价

1. **SDK 不替你拉起子进程。** `StdioTransport` 是「拿现成 FileDescriptor 的 actor」(`init(input:output:logger:)`,0.4.0 起各 tag 均此形态;我核对过 0.4.0 README、0.8.0–0.12.1 源码)。spawn 归宿主 app:Foundation `Process` + 两条 `Pipe`,且 **input/output 要交叉**(transport 的 input = server 进程的 stdout 读端,output = server 的 stdin 写端),**transport 要在 `process.run()` 之前创建**。社区定型代码在 [issue #58](https://github.com/modelcontextprotocol/swift-sdk/issues/58)(maintainer mattt 参与、sebsto 贴出完整可用 init):
   ```swift
   let serverInputPipe = Pipe(), serverOutputPipe = Pipe()
   process.standardInput = serverInputPipe; process.standardOutput = serverOutputPipe
   let transport = StdioTransport(input: serverOutput /*交叉*/, output: serverInput, logger: logger)
   try process.run()
   try await client.connect(transport: transport)
   let result = try await client.initialize()
   (self.tools, _) = try await client.listTools()
   ```
   维护者对「为什么 SDK 不内置 spawn」的口径:在便利与表达力间取舍,倾向文档 + API affordance(#58,2025-06)。→ **Vela 要自己拥有 server 进程生命周期:崩溃监测/重启/超时/优雅退出(SIGTERM 处理走 Swift Service Lifecycle,README 有 Graceful Shutdown 节)。**
2. **取消与超时。** 规范 Security Considerations 明言 clients **SHOULD** implement timeouts;SDK 的 `callTool` 便捷版不带取消句柄,要取消用第二个重载拿 `RequestContext` 后 `client.cancelRequest(_:reason:)`([规范](https://modelcontextprotocol.io/specification/2025-11-25/server/tools)、Client.swift 源码注记)。
3. **沙盒与 PATH。** GUI app 不继承 shell 的 PATH:spawn `npx/uvx` 要么用绝对路径(`/opt/homebrew/bin/npx`),要么 `/bin/zsh -lc` 包一层;#58 里 mattt 明确提示 **App Sandbox 对 App Store 分发有 caveats**(子进程继承沙盒,node 的网络/文件访问受 entitlement 限制)。正面证据:[LocalLM Lab v0.7](https://forums.swift.org/t/build-an-mcp-client-to-your-own-foundation-model-app/89021)(2026-08,Swift 论坛)——一个 **过 Mac App Store 上架**的 macOS app 内嵌 MCP client 连 Slack/GitHub/Notion 等,说明沙盒内可行但属「做了功课的少数派」。Vela 目前非沙盒、自家分发,此项代价低;若未来要沙盒,stdio server 需逐个配 entitlements。
4. **版本风险。** pre-1.0 minor 破坏(README 自认)+ 规范还在演进(2026-07-28 引入免握手 discover、Tasks 转扩展、SEP-2577 提议废弃 Roots/Sampling/Logging)。锁 `from: "0.12.1"`、升级当 chore 票。

---

## 3. 桥接形态:MCP Tool ↔ Vela `ToolSpec`

### 3.1 字段映射(事实)

| MCP `Tool` | Vela | 说明 |
|---|---|---|
| `name` | `ToolSpec.name` | 规范只保证名字**在单个 server 内唯一**([spec](https://modelcontextprotocol.io/specification/2025-11-25/server/tools) Tool Names 节),跨 server 必撞 → 客户端侧必须命名空间化。生态惯例:Claude Code/Agent SDK 用 `mcp__<server>__<tool>`(二手来源:[Medium](https://medium.com/@akshat.mistry/part-vii-tool-design-and-mcp-integration-cf0147c91146)、[claude-code#19882](https://github.com/anthropics/claude-code/issues/19882),后者还暴露 64 字符名超限问题)。Vela 可用 `mcp:<server>/<tool>`,门控与白名单天然按前缀切 |
| `description` | `description` | 直译;`title?` 可拼进描述或丢弃 |
| `inputSchema`(完整 JSON Schema 2020-12:嵌套 object/array、enum、anyOf、default、additionalProperties) | `[ToolParam]`(平面,`type` 仅 `"string"|"number"`) | **最大错配**。两条路:(a) 有损投影——逐 properties 展开顶层参数,非 string/number 的以 string 呈现并在 description 里注明期望形状(bool 写 "true/false"、enum 写可选值列表、array/object 写 JSON 文本);(b) 给 `ToolParam` 加可选的 schema 透传字段(动 AgentCore,属决策票)。`required` 数组 → `ToolParam.required` 可直译 |
| `annotations` | 无对应 | 喂给门控(§4),不进 ToolSpec |
| 调用方向:`ToolCall.arguments: JSONValue` | `callTool(arguments: [String: Value]?)` | **天然契合**,任意 JSON 原样往返;`id` 是模型侧 tool-use id,与 MCP 自己的 JSON-RPC request id 无关,不用映射 |
| 返回方向:`[Tool.Content]` + `structuredContent` + `isError` | `ToolResult{ok, detail 纯文本}` | 有损:非 text 内容(image/audio/resource)目前无处安放——拼成占位文本(如 `[image: 12.3KB]`)或日后扩展 ToolResult;`isError == true` → `ok: false`;`.text` 拼接 → `detail`。规范要求 server 对 structured 结果同时回 JSON 文本,纯文本投影基本可行 |

### 3.2 适配层形态(接口草案级,不写实现)

适配层就是「一个按 server 实例化、产出 Vela 工具的 `ToolExecuting` 装饰源」,对 ToolRegistry 完全透明:

```swift
// 草案形态(事实基础:§1.2 API + §2 生命周期)
final class MCPServerSession {          // 拥有 Process + Client
    init(config: MCPServerConfig) async throws   // spawn → connect → listTools(翻页聚合)
    func listTools() -> [Tool]                    // 订阅 tools/list_changed 重拉
    func call(_ name: String, _ args: JSONValue) async throws -> ToolResult
    func shutdown() async                        // SIGTERM → 超时 SIGKILL
}
struct MCPToolSource {                 // 把 [Tool] 翻译成 [ToolSpec] + 按名分发执行
    // name 前缀 mcp:<server>/、schema 有损投影、result 文本化都在这层
}
```

接入点:组装层把 `MCPToolSource.specs` 并进 `ToolRegistry` 的 tools 字典(或按 AgentProfile 白名单筛子集),外层照旧套 `GatedExecutor`——**门控中间件一行不用改**。

---

## 4. 门控接法

1. **ruleID 形态可行且先例齐备。** `RuleTableGateKeeper.verdict(for:frontmostBundleID:)` 是按 `call.name` + 参数的纯函数,ruleID 已有动态拼法先例(`run-script:\(command)`)。MCP 工具按前缀进规则:`mcp:<server>/<tool>` → `.confirm(ruleID: "mcp:<server>/<tool>", ...)`,放行记忆粒度随 ruleID 粒度走(按工具、按 server、按工具+参数皆可拼)。默认策略(全 confirm / 白名单直通)是「安全与放行」票的事,机制上无障碍。
2. **server 自报注解:定义齐全,可采信度有限。** 规范定义 `readOnlyHint`(默认 false=当会改环境)、`destructiveHint`(默认 true)、`idempotentHint`、`openWorldHint`,全部可选、全称 **hints**,并警告 clients **MUST** 视为不可信除非来自可信 server([schema 源码](https://github.com/modelcontextprotocol/modelcontextprotocol/blob/main/schema/2025-11-25/schema.ts) ToolAnnotations 节)。实测普及度:**filesystem 参考_server 15 个工具 14 个带注解**(10 个 `readOnlyHint: true`,写类 4 个显式 false;[server.ts](https://github.com/modelcontextprotocol/servers/blob/main/src/filesystem/server.ts));fetch 参考server 带了 `read_only_hint=True`([server.py](https://github.com/modelcontextprotocol/servers/blob/main/src/fetch/src/mcp_server_fetch/server.py));**已归档的 github 参考server 0 注解**(grep 全文件无命中)。→ 采纳姿势:`readOnlyHint == true` 只能作为**降档参考信号**(如从 confirm 降为 pass 的候选条件之一),绝不能作为放行依据;缺注解按最坏处理。
3. **规范侧背书。** Tools 页 SHOULD「human in the loop + 对敏感操作弹确认 + 调用前向用户展示工具输入」,与 Vela 门控哲学同构——桥接层只需在 reason 文本里如实呈现 server 名/工具名/参数。

---

## 5. 常用 server 实测可挂性(mac + Swift 客户端)

| server | 现状 | 运行时 | 注解 |
|---|---|---|---|
| **filesystem** | 官方参考 server,活跃维护;2026-07 重构为 `serveStdio` 工厂,**同时应答 2026-07-28(server/discover 免握手)与 2025 纪元(initialize)客户端**——规范版本错位在 stdio 侧已被 server 兜住 | TS:`npx -y @modelcontextprotocol/server-filesystem <允许目录>` | 14/15 带 |
| **fetch** | 官方参考 server,活跃;注意是 **Python** 包(`mcp_server_fetch`,pyproject/uv.lock),跑法 `uvx mcp-server-fetch`(README 写 TS 系 npx 是以讹传讹,源码为证) | Python | read_only_hint=True |
| **github** | **官方参考版已归档**,移入 [servers-archived](https://github.com/modelcontextprotocol/servers-archived)(src/github,grep 无注解);现行官方是 GitHub 自家 [github/github-mcp-server](https://github.com/github/github-mcp-server)(Go,33.9k stars,活跃):远程 `https://api.githubcopilot.com/mcp/`(OAuth/PAT)或本地 Docker/二进制 stdio | Go / 远程 HTTP | 未查 |
| **everything** | 官方测试 server(prompts/resources/tools 全家桶),适合 Vela 的桥接单测 | TS | — |

**Swift 客户端挂载证据(文献,非本机):** issue #58 内 sebsto/phimage 各贴可跑样例([phimage/mcp-cli-test](https://github.com/phimage/mcp-cli-test)、[FoundationModelCli](https://github.com/phimage/FoundationModelCli)、[sebsto 样例](https://github.com/sebsto/mcpserverkit));sebsto 自述「在 Swift 里把管道接对出奇地难」但最终跑通(2025-04/06)。产品级:LocalLM Lab v0.7(§2.3)。**查不到的**:swift-sdk 官方仓库内没有端到端「Swift 客户端 × 官方 filesystem server」的现成 example(Tests 走 InMemoryTransport);我没找到任何一篇声称在 **macOS 沙盒内**经 Swift 客户端跑通 npx server 的一手文章——沙盒结论目前只有维护者 caveat + LocalLM Lab「App Store 可上架」的间接证据。另有一个跨语言警示案例:[powerbi-modeling-mcp#87](https://github.com/microsoft/powerbi-modeling-mcp/issues/87)(2026-04,npx 在 Apple Silicon mac 上静默失败)——stderr 不接走就看不到失败原因,Vela 的 Process 必须收集 stderr。

---

## 6. 反向作 MCP server(一句话评估)

同一包就带完整 Server 端(`Server` + withTool 工具注册、stdio/Streamable HTTP server transports),把 Vela 既有 `AgentTool` 目录反过来暴露的**代码代价很小**(一层 handler 映射);真代价在形态与安全:GUI 进程没法直接被别人 stdio 拉起,要么出一个小 CLI shim 转发到主 app,要么挂本地 HTTP/Bonjour(SwiftMCP 有现成 Bonjour 方案可抄),且外部 agent 的请求必须重新过自己的 `GatedExecutor` 门控——放行语义从「用户的 agent」反转成「别的 agent 驱动用户的机器」,这是独立决策,不并进本轮。

---

## 7. 给决策票的硬结论

1. **客户端定官方 swift-sdk(0.12.1),无第二候选**;SwiftPM 直引、macOS 13+/Swift 6 与 Vela 无冲突。风险只有 pre-1.0 破坏性 minor + 规范快跑(2026-07-28 已出),锁版本当升级 chore 即可。
2. **SDK 不管子进程:Vela 必须自己拥有 Process 生命周期**(spawn/交叉管道/崩溃重启/超时/取消/SIGTERM/SIGKILL/stderr 收集),这是桥接层最大的一块自建工程,形态已被 issue #58 社区定型,照抄即可。
3. **桥接是纯装饰器**:MCP 工具以 `mcp:<server>/<tool>` 前缀进 ToolRegistry,`ToolCall.arguments(JSONValue)` 与 MCP `[String: Value]` 天然往返,`GatedExecutor`/规则表**零改动**;唯一实质错配是 `inputSchema`(富 JSON Schema)→ `ToolParam`(平面 string/number)的有损投影,「写规格」票要拍板投影策略(有损描述 vs 给 ToolParam 加透传字段)。
4. **门控按前缀进规则表可行**;server 自报注解(readOnlyHint 等)定义齐全但规范明言 MUST 视为不可信,普及度 uneven(filesystem 14/15、fetch 有、归档 github 零)——只能当降档参考信号,默认档位策略留给「安全与放行」票。
5. **首发 server 选型建议**:filesystem(npx)做打通样板、everything 做单测样板、fetch 注意是 Python/uvx;github 走 GitHub 官方 Go server(远程 HTTP 或本地 Docker),参考版已归档不要用。

---

## 来源清单

- swift-sdk:[repo](https://github.com/modelcontextprotocol/swift-sdk) · [Releases](https://github.com/modelcontextprotocol/swift-sdk/releases) · [README](https://github.com/modelcontextprotocol/swift-sdk/blob/main/README.md) · 源码 [Client.swift](https://github.com/modelcontextprotocol/swift-sdk/blob/main/Sources/MCP/Client/Client.swift) / [StdioTransport.swift](https://github.com/modelcontextprotocol/swift-sdk/blob/main/Sources/MCP/Base/Transports/StdioTransport.swift) / [Server/Tools.swift](https://github.com/modelcontextprotocol/swift-sdk/blob/main/Sources/MCP/Server/Tools.swift)(0.12.1 tag 已核对同形)
- MCP 规范:[Tools(2025-11-25)](https://modelcontextprotocol.io/specification/2025-11-25/server/tools) · [schema.ts ToolAnnotations](https://github.com/modelcontextprotocol/modelcontextprotocol/blob/main/schema/2025-11-25/schema.ts) · [版本索引 llms.txt](https://modelcontextprotocol.io/llms.txt)
- 参考 server:[servers repo](https://github.com/modelcontextprotocol/servers) · [filesystem/server.ts](https://github.com/modelcontextprotocol/servers/blob/main/src/filesystem/server.ts) · [fetch server.py](https://github.com/modelcontextprotocol/servers/blob/main/src/fetch/src/mcp_server_fetch/server.py) · [servers-archived](https://github.com/modelcontextprotocol/servers-archived) · [github/github-mcp-server](https://github.com/github/github-mcp-server)
- 客户端工程:[swift-sdk issue #58](https://github.com/modelcontextprotocol/swift-sdk/issues/58)(sebsto/phimage/mattt) · [phimage/mcp-cli-test](https://github.com/phimage/mcp-cli-test) · [sebsto/agentkit](https://github.com/sebsto/agentkit) · [Cocoanetics/SwiftMCP](https://github.com/Cocoanetics/SwiftMCP) · [MacPaw/mcp-swift-sdk](https://github.com/MacPaw/mcp-swift-sdk)
- 实战/沙盒:[LocalLM Lab(Swift 论坛)](https://forums.swift.org/t/build-an-mcp-client-to-your-own-foundation-model-app/89021) · [powerbi-modeling-mcp#87](https://github.com/microsoft/powerbi-modeling-mcp/issues/87) · [claude-code#19882](https://github.com/anthropics/claude-code/issues/19882) · [Medium: mcp__ 命名](https://medium.com/@akshat.mistry/part-vii-tool-design-and-mcp-integration-cf0147c91146)
