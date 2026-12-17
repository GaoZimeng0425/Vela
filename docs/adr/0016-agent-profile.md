# AgentProfile:多 agent 的定义、配给与声明式订阅

2026-10-23(决策票 `.scratch/event-driven-agents/issues/02`(目录已于 ab0dd99 删除,见 git 历史))。实施状态(2026-10-27 盘点):未实施;2026-12-17 第 1、3 条已实施(用户 agent 配置、skill 引用,连同第 3 条依赖的 MCP 挂载),与原文不同的地方见文末「实施记录与修订」。第 4 条「无人认领落通用助手」已被 ADR-0015 第 4b 条推翻——无人认领的事件只记录不唤醒。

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

## 实施记录与修订(2026-12-17)

第 1 条(用户 agent)与第 3 条(skill)已实施,按用户 2026-12-17 拍板的口径;与原文不同的地方:

1. **用户 agent 放在 `~/.vela/agents/<id>.json`**,不是原文的 `~/Library/Application Support/Vela/Agents/*.json`(数据根目录已搬到 `~/.vela`,ADR-0020)。一个文件一种,文件名就是 id;与内建的同名就覆盖它,写了的字段换掉、没写的沿用内建的。字段:`summary`、`systemPrompt`(新 agent 必写)、`tools`(工具名数组,可带尾部 `*`;或写 `"all"`)、`skills`、`mcp`、`observesScreen`、`usesScreen`、`maxConcurrent`。认不得的字段算错,坏文件不采用并提示;`skills`、`mcp` 里重复的名字只算一个。
2. ~~**只在启动时读,没有热重载**(原文是「启动扫描 + 热重载」):路由表的节点按 agent 类型建,启动时才建;改了要重启 app。~~ 被 ADR-0031 取代(2026-12-17):启动时读一次,运行中用 /reload 重新读,不自动监视。
3. **skill 放在 `~/.vela/skills/`**(原文是 `Skills/*.md`):两种写法都认——目录里一个 `<name>.md`,或 `<name>/SKILL.md`(Agent Skills 开放标准,agentskills.io/specification;别处下载的 skill 不用改就能放进来)。front-matter 必填 `name` 与 `description`,名字以 front-matter 为准、要与文件名一致。每件任务开工时现读,正文直接接在系统提示词后面(不做按需加载);**只注入干活 Agent,主 Agent 不注入**。名字不像 skill 的文件(README.md)、没有 SKILL.md 的目录不当 skill,也不报;文件本身坏了、或 agent 引用了却没加载成的,记日志并提示。
   - 主 Agent 部分已被 ADR-0030 取代(2026-12-17)。
4. 第 2 条「首批三预置」:ADR-0024 拆分后内建的是 `desktop` 与 `rewrite` 两份;第 5 条「每 agent 独立链」:干活 Agent 一次性,放行记忆按一次运行隔离(ADR-0024 4.2)。这两条这次没有动。
5. Consequences 里的 `mcp:` 前缀改为 `mcp__`(ADR-0018 实施记录第 1 条)。
