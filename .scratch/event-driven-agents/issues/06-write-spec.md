# 06: 写规格收口

Type: grilling
Status: resolved

## Answer(2026-10-23)

产物已落盘:

- **spec.md**:9 节模块规格(事件/EventHub/热键统一/AgentProfile/skill/手/无人值守运行时/注入防护/MCP 桥)+ M1–M6 里程碑(事件地基→多 agent→无人值守→手升级→MCP→观测)+ 硬验收 + 与 m2-closeout 对账;事件源适配器不占里程碑(协议定稿后按需加)。
- **ADR 0015–0018**:0015 事件总线与并发(含 Helper 拆分条件)/0016 AgentProfile/0017 无人值守三级制/0018 MCP 桥(含参数投影定稿:标量平铺、嵌套收 JSON 文本)。
- **CONTEXT.md**:新增词条「事件/事件源/事件总线/AgentProfile/skill/无人值守/手/键鼠令牌/挂起」。

图收工:六票全 resolved,雾区清空(agent 管理 UI、观测面板 UI、Vela 反向作 MCP server、skill 目录化演进留雾)。下一步 = /implement-spec 按 M1(事件地基)开工,或先 /to-tickets 拆 M1 票。
Blocked by: 01, 02, 03, 04, 05

## Question

把全部决策收口成可开工的产物(对齐 voiceos-v1/11 号票的收口形态):

- `.scratch/event-driven-agents/spec.md`:模块划分(事件总线/事件源适配器/AgentProfile/MCP 桥/回复适配器)、每模块职责与协议签名、验收标准、里程碑切分(M? 先地基后源后 agent 后 MCP)。
- 配套 ADR(事件总线与并发模型、AgentProfile、MCP 桥接、无人值守安全各一条,编号顺延 0015+)。
- CONTEXT.md 补词条(「事件」「事件源」「AgentProfile」等,走 domain-modeling)。
- 与既有工单的对账:m2-closeout 剩余票(听写润色等)与本规格的先后关系。
