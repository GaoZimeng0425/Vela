# ADR-0009:工具协议 = provider 原生 tool-use,v1 九个本地工具,不引 MCP

- 状态:已接受(2026-10-16,票 05)
- 部分被 ADR-0011 取代:工具清单收敛为 click/type_text/press_key/scroll/open_app/run_shortcut + look,元素按 ref 定位
- 「不引 MCP」已被 ADR-0018 取代(2026-10-23;MCP 桥 2026-12-17 已实施)
- 关联:spike `spikes/agent-loop/`(ToolSchema/AgentTool/ToolRegistry 已落地);ADR-0004

## 背景

大脑操控电脑需要本地工具目录。候选:provider 原生 tool-use / MCP 客户端。v1 工具全本地内置,无外部 server 需求;MCP 会引入传输、版本、信任面。

## 决策

- 沿用 spike 的 `AgentTool` 协议(`schema` + `execute(argumentsJSON:) -> ToolResult`,ToolResult 纯文本 ≤2K);
- schema 增加 `risk: {safe | confirm}` 静态字段喂 ADR-0008 门控;**不做** definitionHash(全本地内置,无漂移源);
- **v1 九工具**:`type_text` / `press_key` / `click` / `move_mouse` / `scroll` / `select_all` / `delete_selection` / `open_app` / `read_window_text`;
- MCP 不进 v1;将来 `MCPToolAdapter`(把外部 MCP server 的工具桥接进 ToolRegistry)留 v1.x。

## 后果

- 正面:与 GLM 双协议 tool-use 兼容(已真机验证并行调用);工具面小可全测。
- 负面:工具粒度固定,新需求要发版——接受(v1 自用);九工具清单就是 v1 的操控能力边界。
