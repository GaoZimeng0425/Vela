# 运行中重新加载配置(/reload)

2026-12-17。对话窗口的 /reload 调组装根的 `AppEnvironment.reloadConfiguration()`,一次重新加载三样:MCP、skill、干活 Agent 配置;返回一句摘要,对话窗口用状态提示显示。范围由用户拍板。路由表与 triggers.json 本来就有监视器自动重载(TriggerSources),不在这里。

## 决策

1. **MCP:全部断开,用到再按新配置拉起**。重新加载时现读 mcp.json(有错照旧整份不采用、沿用上一份),把所有会话换下;新会话仍按 ADR-0018 第 5 条「用到才连」,不立刻全部拉起——没有 agent 用到的 server 不该因为重新加载就跑起来。摘要报「断开了几个」。
2. **在途的 MCP 调用不打断**:换下的旧会话不再接新调用,等在途调用交回结果再断开、收掉进程(每次调用本来就有 60 秒时限,等不了太久)。直接断开会让在途调用以「server 退出了、可能已执行」收场,比等它做完更糟。
3. **已开工的任务之后再调 MCP 工具**:它的工具目录按 server 名指路,下次调用按当时的 mcp.json 现建会话、现连;配置里没了这个 server 的,回一条说清楚的失败(不是「没挂上」)。换下之后才到达旧会话的零星调用回「旧连接已收掉、这次没发出,可以再调」。
4. **skill:只重扫计数**。skill 本来就是每件任务开工时现读(ADR-0016 第 3 条),重新加载只扫一遍目录,报「N 个,M 处问题(首条)」。
5. **干活 Agent:运行中换,不重启**。重读 ~/.vela/agents,口径照 AgentProfileStore:坏文件不采用(覆盖内建的坏了用内建的),问题报出来。按新 profile 重建全部干活 Agent;在跑的运行握着开工时那份(旧配置跑完),排队的与之后来的用新的。
6. **路由跟着换**:按新的类型清单重建默认表(RouteTableLoader.replaceDefaults)与校验规则(TaskRouteRules 的 workerKinds),重读 routes.json 并装进 hub;routes.json 引用了新 agent 的,换完就能采用;主 Agent 能派的活按装好的表重算(MainAgentTools.replaceKinds)。校验沿用规则 7:produces 与 hub 同一判定(RouteTable.declares),否则 hub 静默拒收。
7. **先后**:换池子、接新节点 → 装新表 → 换主 Agent 能派的活 → 断开已去掉的节点;去掉的类型在装表前就先从能派的活里拿掉。任何时刻投到的事件都有人接、交回的事件都有声明。
8. **去掉的类型还有任务排队或在跑:先留着(旧配置)**,摘要写明「跑完后再重新加载才去掉」。立刻去掉的话,它交回的结果没有路由声明会被 hub 拒收,看板上的卡停在半路。
9. **几次重新加载排成一串**(ConfigReloader):两次交错着换干活 Agent 会把节点接乱。

## Consequences

- 改 agents、mcp.json 不用重启 app;但仍不自动监视这两处——要用户发 /reload。
- 坏掉的用户 agent 文件在重新加载时就消失(与启动同口径),不像 routes.json 那样沿用上一份;摘要会报出来。
- routes.json 引用了被去掉的 agent 时,新规则下它不合格,沿用上一份有效的表(仍含那个节点),投给它的事件会留在日志里待取;摘要报出 routes.json 没采用,改 routes.json 后自动重载。
- 同一个 server 两件任务同时开工会各连一次(会话的 prepare 没有去重)——重新加载前就有,这次没改。
