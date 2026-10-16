# 05 工具协议

Type: grilling
Status: resolved
Blocked by: 01

## Question

本地工具的协议与目录:

- Swift 侧工具定义怎么声明:原生 tool-use JSON(随 01 的模型走)/ 自定义 schema / MCP client(若 MCP:进程内 server 还是外部);
- 参数校验、执行结果回传格式、流式进度上报;
- 工具目录:v1 内置哪些动作(打字/点击/滚动/开 App/读屏/…)、如何组织成模块;
- 高危动作的分级标记字段(喂给 09 确认门控);
- 参考原版:服务端 catalog + definitionHash 防漂移(我们单用户本地版可以简化到什么程度)。

产出:协议格式定稿 + v1 工具清单。

## Answer

五项拍板(用户 2026-10-16 确认):

1. **协议:provider 原生 tool-use JSON**,沿用 01 spike 的抽象(`ToolSchema{name,description,parametersJSON,risk}` + `AgentTool{schema, execute}` + `ToolRegistry`),双适配器各自序列化。**v1 不引 MCP**;将来经 `MCPToolAdapter`(把外部 MCP server 桥接成 AgentTool)接入,进雾。组织:每能力模块各自暴露工具数组,装配层聚合——与适配器铁律一致。
2. **v1 工具清单(9 个)**:`type_text` / `press_key` / `click` / `move_mouse` / `scroll` / `select_all` / `delete_selection` / `open_app` / `read_window_text`(整窗深读,对应原版 window-text-reader)。不做 `read_screen`/`get_selection`——04 已定每轮重采上下文包,模型天然可见屏幕与选中。系统数据工具(Calendar/iMessage 等)在雾。
3. **结果回传**:`ToolResult{output: String, isError}` 纯文本;大输出按 04 预算截断(≤2K 字符)。流式进度上报 v1 不做(无长任务工具)。
4. **高危分级**:`ToolSchema` 增加 `risk: {safe, confirm}` 两档元数据字段,门控引擎(09)读取;工具级映射与参数级风险(如 press_key ⌘Q)由 09 拍。
5. **definitionHash 防漂移:v1 删除**。原版需要它是因服务端下发 catalog;我们全本地内置随 app 编译,无漂移源;将来引 MCP 远端目录时再加回(spec 记录删除理由)。
