# 13: 中止日志配对

**What to build:** 任何结局(收口、步数用尽、拒绝放行、打断)下,Agent 会话日志里每个工具调用都有对应结果(未执行的补「已取消:原因」),AgentFlow 能拿到中止时的完整日志。这是以后多轮追问复用日志的前提;本票不实现多轮追问本身。

**Blocked by:** None (can start immediately)

**Status:** resolved

- [x] AgentLoop 单测:拒绝放行(同批两调用全配对)、执行中打断(真实结果保留不重复)
- [x] 形态 = `LoopAborted`(conversation + reason + underlying);AgentFlow 存 `lastLog`;面板行为一致(underlying GateDenied→已取消播报,取消→idle;循环外直调 executor 的裸 GateDenied 保留原 catch——AgentFlowTests 抓的)
- [x] ADR-0011 待办已划线,契约写入(每个 tool_calls 都有对应 toolResult)
- [x] 全量测试连跑 3 轮全绿(336 tests)

2026-10-21 实现:AgentLoop 中止路径(执行前/执行中取消、GateDenied、决策阶段取消)统一补配对后以 `LoopAborted` 交付;同批余下调用补「已取消:会话被打断」;已入账的真实结果保留不重复(执行后取消走 LoopAborted 直抛,不经 catch 再补)。
