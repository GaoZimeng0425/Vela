# MCP 桥接:swift-sdk + 自管进程 + 纯装饰器入注册表

2026-10-23(调研 `.scratch/event-driven-agents/research/03-mcp-ecosystem.md`(目录已于 ab0dd99 删除,见 git 历史) + 决策票 05)。v1 时期「不引 MCP」(ADR-0009)就此退役。实施状态(2026-10-27 盘点):未实施。

## 决策

1. **SDK = 官方 modelcontextprotocol/swift-sdk**(0.12.x,与 Apple 协作维护,Swift 6 兼容):生态里唯一成熟选项,不备第三方。
2. **server 进程自管**:swift-sdk 的 StdioTransport 只接收现成 FileDescriptor——spawn/交叉管道/崩溃重启/超时/stderr 收集全部自建(Foundation Process),是桥接层最大单块工程。崩溃重启退避,stderr 入事件日志。
3. **纯装饰器入注册表**:MCP 工具以 `mcp:<server>/<tool>` 前缀生成 ToolSpec 进 ToolRegistry;profile 白名单同池过滤;GatedExecutor 零改动。
4. **参数投影**:inputSchema 标量平铺 ToolParam(boolean→string "true"/"false");嵌套 object/array 收成单 string 参数(「JSON 文本」);enum 并入 description。
5. **默认需放行 + 链记忆**:MCP 工具首次执行 confirm,放行进该 agent 的链后免扰;server 自报注解(readOnlyHint 等)规范明言不可信,只作降档参考;挂载=可用≠信任。

## Consequences

- 工具面从「全本地内置无漂移源」变为含外部动态源——ToolSpec 运行时可变,definitionHash 类缓存失效策略进实现票。
- server 生命周期=profile 挂载驱动(有 agent 声明才拉起,idle 退出),不做全局 server 池。
- Vela 反向作 MCP server(暴露自身能力)调研已估可行但本轮不做,进雾区。
