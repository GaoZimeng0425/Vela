# ADR-0011:编排骨架 = 会话日志 + 唯一循环 + 结构化取消;感知 = AX ref 快照优先,视觉按需

- 状态:已接受(2026-10-19,架构讨论会话用户拍板:方案 B / 引入 AgentCore / 工具收敛)
- 部分取代:ADR-0001(共享类型归属)、ADR-0004(客户端形态)、ADR-0008(risk 字段、门控位置)、ADR-0009(工具清单)、ADR-0010(上下文包「每轮带图」)

## 背景

M2 迭代后编排层集中在两个类:`AgentFlow`(循环、历史、门控等待、面板、TTS)与 `GLMThinking`(提示词、模型路由、协议编解码、重试)。暴露的问题:

- 会话不是一等数据:每轮由 `transcript + turns` 重建消息;参数被压成 `[String: String]`,回放时手拼 JSON(引号/换行 → 非法 JSON);同一概念在 Brain/Tools 各有一份镜像类型。
- 没有结构化取消:热键路由 `await` 整个会话,执行中按键排队、结束后被陈旧回放;「打断播报/取消任务」做不出来。
- 每轮带图 → 决策一律落到视觉弱模型;AX 只作为工具存在(找元素返回坐标,再按模糊名重搜取第一个)。

## 决策

**1. AgentCore(纯 Swift,无 AppKit)是编排内核**,定义 Brain 与 Tools 共享的类型:`JSONValue`、`ToolCall/ToolResult/ToolSpec`、`Conversation`(只追加日志,Codable)、`LanguageModel`(流式事件)、`AgentLoop`(全仓唯一循环)、门控(`RuleTableGateKeeper` + `GatedExecutor` 中间件 + `Approving`)。ADR-0001「共享类型定义在产出方」改为「跨能力的核心类型定义在 AgentCore」;GateKeeper 模块并入。

**2. 循环只做一件事**:观察 → 问模型 → 逐个执行调用 → 结果回喂,直到不再调用工具或步数用尽。门控是执行器装饰(循环不认识门控);界面是事件回调(循环不认识面板);发给模型前只保留最近一条观察(日志本身不丢)。**一轮只执行第一个调用**,其余回「未执行」(协议要求每个调用都有结果):GUI 动作每一步都应基于最新观察,也堵住「同批里先切前台、门控读到旧 app」的检查-执行错位。

**3. 会话 = 一个 Task,打断 = 取消**。`SessionCoordinator` 同一时刻只有一个会话:按下 = 取消当前会话 → 等它收尾 → 再开新会话。热键路由不 await。取消只在两步之间生效:GUI 工具与听写终稿一旦开始就做完(注入器的时序 sleep 在已取消任务里会变 no-op,⌘V 可能贴进旧剪贴板);只读工具(`look`)可打断。等收尾期间就松键 = 只起打断作用;按住 ≥400ms 才算「说了话没录上」并提示重说。免提(⌘⌥Space)随之落地。

**4. 感知:AX ref 快照优先,视觉按需(方案 B)**。每轮观察 = 前台窗口 AX 快照(可交互元素带 `[eN]`、焦点、选区、窗口文字;节点/元素/文字/墙钟四重预算,元素满了仍继续收文字,窗口外元素不占名额;Electron 设 `AXManualAccessibility`)。ref 按元素身份跨快照稳定、单调递增、绝不复用——引用已消失元素只会明确报错。注入防护:观察内容行一律以 `│ ` 开头、内容里的换行与「」被清洗(无法伪造「用户说」行);look 结果标为数据。决策用文本模型(当时定 glm-5.3,不带图;默认后由用户拍板改为 glm-5.3-flash,见文末 2026-10-21 基准);视觉降为 `look(question)` 工具(glm-5.3-flash 看截图回答,可给坐标)——这正是路线图里 GroundingModel 适配器的位置,换 Jev/d1 只换注入的 LanguageModel。

**5. 工具 12 → 7 + look**:`click(ref|x,y)`、`type_text(text, ref?)`、`press_key`、`scroll(dy, ref?|x,y)`、`open_app`、`run_shortcut`、`run_script(command, timeout_seconds?)`(2026-10-20,M2 工单 12),外加 `look`。全选/删除选中 = `press_key cmd+a / delete`;读窗口/找元素 = 每轮观察自带。语义点击:AXPress 成功即止;结局不确定(应用忙,`cannotComplete`)时**不补坐标点击**(防双击);聚焦须读回核实。工具 `risk` 字段删除(规则表是唯一判据)。门控按**解析后的按键语义**判(与 press_key 共用 AgentCore.KeyChord):任意修饰键的回车、ctrl+m/j/o 在终端都算回车,任意带 ⌘ 的 Q 都要确认;往终端打带换行的文字 = 按回车(共用 `terminal-enter`)。`run_script` 每条命令都要放行,放行记忆按命令(去首尾空白后;ruleID `run-script:<命令>`:同一条本会话只问一次,换一条重问),面板显示完整命令;面板没法完整如实展示的命令(空、超 400 字或 10 行、含不可见 / 双向控制字符)门控直接 `reject`,不问用户、以失败结果回喂。用户的登录 shell 在主目录下执行(stdin 为空设备),只回读输出尾部 2000 字 + 退出码,跑完即算成功(退出码交大脑判断),超时默认 30s、上限 120s;终止发给整个进程组,1s 后整组强杀。跑子进程的工具(run_shortcut、run_script)走 ProcessRunner 有界运行,可打断:超时或会话取消立即返回并终止子进程(工单 20)。

**6. 客户端 = OpenAI 兼容 SSE 流式**:文本增量即时上报(面板「思考中」显示模型吐字);tool_calls 分片按 index 拼接(GLM `tool_stream`);只在首个增量前、且仅对瞬时错误(网络/5xx/429)重试一次;取消、超时、4xx 不重试。`finish_reason` 为 length/sensitive、流既无结束原因也无 `[DONE]`、或 200 里夹带 error 时一律报错——被拦截/截断的调用绝不执行。思考强度 `reasoning_effort: low`。

**7. Edit 快路径(按住 Agent 热键 + 有选区)**:一次模型调用改写选区,结果用 `type_text` 覆盖(经门控);模型判定不是改写指令时回「【转交】」,进普通 Agent 循环。

## 实测(2026-10-19,本机)

| 项 | 结果 |
|---|---|
| AX 快照(Slack/Electron,首轮设 AXManualAccessibility 后) | 80 元素 + 96 段文字 / 52ms;未预热时 9 元素 / 18ms |
| 决策(glm-5.3,合成请求,带 7 工具) | 正确选 `type_text{ref:e1}`;4.6–5.0s/轮,无文本增量(始终思考) |
| 关思考 | HTTP 400 code 1210「始终思考,不支持关闭」→ 只能 `reasoning_effort: low`(4.6s) |
| look(glm-5.3-flash,合成 800×600 图) | 坐标 (300,200) 准确;2.9–4.1s |

## 后果

- 正面:新能力 = 新 Mode/新工具/新传感器,不碰循环(Edit 快路径即首例);日志可落盘回放;打断/免提/放行重置统一为取消;门控覆盖不因工具改名漏掉(规则按名字+参数)。
- 负面/待办:
  - 决策延迟 ~5s/步是体验瓶颈(模型侧);候选:flashx 等更快文本模型、首步规则直达。
  - **2026-10-21 基准实测(工单 10,`--selftest llm`)**:5 场景 × 3 次 × 3 候选,两轮。glm-5.3-flashx 22/30 正确、中位 ~4.5s(最快);glm-5.3 20/30、~4.8s;glm-5-turbo 24/30(press-enter 3/3 最稳)、~5.2s。基准判据原选 flashx;**用户拍板默认 = glm-5.3-flash**(第三轮补测 13/15 本轮最准、press-enter 3/3,与拍板同向)——chat-only 场景三家普遍过度调工具(0~1/3),提示词已含「无需工具直接答」,真机 system prompt 里有对应约束。模型可运行时改(设置→模型)。
  - ~~热键无组合键识别:fn+方向键、⌃⌥+方向键会触发会话;⌘⌥Space 与访达搜索冲突~~ → 已由 ADR-0012 解决(用户录制的独占组合键 + 确认式按下)。
  - ~~中止(拒绝放行/取消)时日志被丢弃、同批余下调用无结果~~ → 已由工单 13 解决(2026-10-21):中止以 `LoopAborted` 交付,conversation 已配对(未执行补「已取消:原因」),AgentFlow 存 `lastLog`;契约 = 每个 tool_calls 都有对应 toolResult。
  - 不可打断的长工具会拖住下一个会话:~~`run_shortcut`(≤30s)~~(工单 20 已改为可打断)、`open_app` 内同步 `waitUntilExit`。
  - 删除 move_mouse 后,只在悬停时出现的界面要借 `scroll` 的 x/y 或 look 变通。
