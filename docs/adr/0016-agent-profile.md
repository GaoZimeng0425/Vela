# AgentProfile:多 agent 的定义、配给与声明式订阅

2026-10-23(决策票 `.scratch/event-driven-agents/issues/02`(目录已于 ab0dd99 删除,见 git 历史))。实施状态(2026-10-27 盘点):未实施。第 4 条「无人认领落通用助手」已被 ADR-0015 第 4b 条推翻——无人认领的事件只记录不唤醒。

## 决策

1. **预置内建 + 用户 JSON**:预置 agent 内建 app 资源;用户 agent = `~/Library/Application Support/Vela/Agents/*.json`,同名覆盖预置,启动扫描+热重载。设置 UI 后补(雾区)。
2. **首批三预置**:通用助手(全工具+事件兜底+热键默认)、电脑操控专精、无人值守巡检(无高危动作)。
3. **skill = markdown 指令文档**:`Skills/*.md` front-matter 带名,profile 按名引用注入 system prompt;可执行能力交给 run_script,不新造运行时;多 agent 共用。
4. **声明式订阅 + 兜底**(2026-11-15 ADR-0023 提议:订阅统一并入路由表,profile 即 agent 节点;分发改为全部投递,本条的择一决胜规则作废):agent 声明要什么事件(source/type),总线按声明分发,无人认领落通用助手;多匹配时精确 type 优先于通配、声明序决胜。
5. **每 agent 独立链**(配合 ADR-0017):放行记忆与延续链按 profile.id 实例化,信任不跨 agent 扩散;落盘 `Agents/<id>/last-session.json`。

## Consequences

- ToolRegistry 全集按 profile.tools 过滤后注入执行器;MCP 工具(`mcp:` 前缀)同池过滤。
- ADR-0008/0014 的「会话/延续链」隔离单位再次升级:一场热键会话 → 一条延续链(0014)→ 每个 agent 各自的链(本条)。
- profile 挂载 = 可用 ≠ 信任:可用性(白名单)与放行(门控)两层正交。
