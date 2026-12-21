# MCP 桥接:swift-sdk + 自管进程 + 纯装饰器入注册表

2026-10-23(调研 `.scratch/event-driven-agents/research/03-mcp-ecosystem.md`(目录已于 ab0dd99 删除,见 git 历史) + 决策票 05)。v1 时期「不引 MCP」(ADR-0009)就此退役。实施状态(2026-10-27 盘点):未实施;2026-12-17 已实施,与原文不同的地方见文末「实施记录与修订」。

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

## 实施记录与修订(2026-12-17)

已实施(模块 `Sources/MCPServer/`,模块名与模块里的主角类型 `MCPClient`(错误类型 `MCPClientError`)都是 2026-12-17 用户定的名字,原先照 `ShortcutsBridge` 起的 `MCPBridge` 已改掉,本记录的标题与文件名保留当时的叫法;组装根接线在 `Sources/Vela/MCP/`;门控规则 8 与工具名在 `AgentCore`)。与上面原文不同的地方,按用户 2026-12-17 拍板的四件事与实施中的订正:

1. **工具名是 `mcp__<server>__<tool>`**,不是原文的 `mcp:<server>/<tool>`:冒号与斜杠过不了 OpenAI 兼容接口对函数名的字符限制(只许字母、数字、下划线、连字符,最长 64)。名字清洗成合法字符,超长的截短后补 6 位哈希;同一个 server 里两个工具清洗后同名的(「a.b」与「a_b」),后到的也补哈希,两个都留着。
2. **MCP 工具与内建工具注册表并列,不进注册表**:桥给一件 agent 一份自己的 `ToolExecuting`(`MCPMountedTools`),组装根用 `CombinedTools` 把它接在内建目录后面。效果与原文相同——白名单同池过滤、`GatedExecutor` 零改动、门控经同一条链覆盖;区别只在注册表本身没动,Session 与 AgentCore 都不认识桥(ADR-0022 第 6 条)。
3. **不给「始终允许」**(原文第 5 条是「放行进该 agent 的链后免扰」):每件任务里每个 MCP 工具第一次用都要放行,放行记忆按一次运行(与 ADR-0024 同口径)。审批卡上写明 server、工具与参数原文;参数太长或带不可见、双向控制字符的直接拒(emoji 序列里的零宽连接符、旗帜的 tag 字符、文字间的零宽禁连不算,它们在卡上如实显示)。模型编出来的工具名(目录里没有的)以失败回喂,不弹审批。server 自报的注解(`readOnlyHint` 等)完全不读,也不拿它降档。
4. **远程 server 也做**:本地 server 走 stdio(进程自管,与原文第 2 条一致),远程 server 走 SDK 自带的 Streamable HTTP 传输。远程只支持配置里写死的请求头(含 token),没有 OAuth;HTTP 传输也没有「对端没了」的通知,只有本地的看得出进程退出。
5. **生命周期**:每件任务开工时按需拉起、取工具清单;拉不起或中途退出按 2、4、8…最多 60 秒退避重连;空闲 5 分钟断开;应用退出前全部断开。一次调用最多等 60 秒,超时就断开。进程退出、调用超时、运行被停止、请求没送到或回包没收到时,在途的调用一律按「可能已经执行了,不要盲目重试」回喂(本地与远程同一口径);server 明明白白回了错的才算失败。
6. **stderr 没有进事件日志**(原文第 2 条):只留最后 30 行,出事时(没启动好、退出、超时)随问题写进 DebugLog 并弹状态浮窗(同类 30 秒内一次),平时刷的日志不逐行报。不进事件总线(`events.sqlite` 是 agent 之间传话的通道,ADR-0023);要让主 Agent 知道 MCP 出了问题得另立项。
7. **SDK 用 0.12.1**(原文写 0.12.x;官方另有 1.0 候选版,没有采用)。它的 `callTool` 不返回 `structuredContent`,回喂只有文字内容。
8. **配置文件是 `~/.vela/mcp.json`**(原文没定):server 按名字定义,agent 配置里按名字挂载(ADR-0016);文件里可能有密钥,只认属主是自己、权限 600 的;每件任务开工时现读,改了下一件任务就生效。环境变量与请求头的值里可以写 `${变量}`。

## 实施记录:MCP 出了问题让主 Agent 知道(2026-12-21)

第 6 条留下的「要让主 Agent 知道 MCP 出了问题得另立项」在这一天做了。口径是「模型只提案、系统来裁决」:只给它事实——哪个 server、出了什么、它的工具这次用不用得了——不替它决定下一步;不加新的界面,走既有通道:插队格(ADR-0024 4.4 第 5 条「捎话」同一条路)与任务结果。

1. **一句事实**:`MCPProblem.agentNotice`(MCPServer)把一条问题渲染成给模型读的一行。插队格里的插话与任务结果里带的事实都用它。
2. **插话的写法**:`MainAgentInput.systemNotice`(Session)定「〔系统 · 标题〕\n事实」一种写法。主 Agent 在跑的这一轮由 `MainAgentRunner.steer(title:text:)` 放进插队格,下一个步边界读到;干活 Agent 在跑的那次运行由池子经 `WorkerAgentRunner.steer`(已有的)放。来源标签的来处(语音、任务结果……)里没有「系统」,读回认不出标签的按资料待它——正是要的口径。
3. **路由与节流**:`AgentAssembly.noteMCPProblem`(组装根)接 MCP 接线的出口 `MCPMounting.onAgentProblem`:挂了这个 server 的干活 Agent、正在跑的那几件各捎一句(排在队列里没开工的不捎——它开工时自己的开工准备会现报,那时的事实才是新的);主 Agent 自己挂了这个 server、且正在一轮里跑的,同样捎一句,同一件事(server、类别)半个钟内不重复——那句话已在账上,反复插只是吵。两边都是插进去了才记「已插」:没放进去的(正在收尾的那一瞬),同一件事再来照插;干活 Agent 的一次运行里同一件也只插一条。都不在跑就不动:下一轮开工准备会再遇一次、再捎一次。
4. **结果带事实**:`MCPMounting` 里的 `ProblemSink` 记近 15 分钟的问题(最多 20 条);干活 Agent 的池子收尾时取「这次运行的这段时间、它挂的 server」报过的问题,完成的接在结论后面、失败的接在说明后面(没有说明就以事实为说明),最多 3 条;已停止的不带(用户自己停的,结果只说停止)。失败详情由此写明是哪个 server、什么问题,不再只剩「工具不存在」。
5. **默认(用户没拍板、按「代价小、撤得回」定的)**:半钟的重复窗口;主 Agent 空闲时不叫醒,只在它跑着的轮里插;排队任务不预先捎;结果最多带 3 条;系统插话不占新的来源标签,消息列表按普通资料出行。要改都是一条常数或一条路由的事。
6. **没验的**:全部用假 server 在测试里验(MCPServerSessionTests、MCPMountingTests、WorkerAgentPoolTests、AgentAssemblyTests、MainAgentRunnerTests),真 server 没接过。已知覆盖不到的:任务在退避窗口里开工时,开工准备不报(退避期间不重报是上面第 5 条定的老规矩)、那一次运行拿不到事实;「没配置」的报法带去重,同一 app 运行里第二件起的任务同样拿不到——只有结果查询窗口里有问题的才有。
