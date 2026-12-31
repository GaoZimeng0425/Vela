# 交接:工具卡与问人面板(第 3–5 批)

2026-12-30写成,12-31 更新。给在 Vela 仓库里接手的 agent。需求与分批在 `docs/ideas/tool-cards.md`:第 1 批「审批卡只能按掉」已上线(ADR-0060,develop 36b12ae6);第 1b 批「通用 toast」(ADR-0062,develop 369cafc4)与第 2 批「问用户的工具与问卡」(ADR-0063)**2026-12-31 也做完了**——第 3 节留着当规格与代码地图,已经对过的不再做,接着做第 4 节(工具卡)或第 5 节(手机)。这份只写**怎么接着做**:代码地图、每批的规格与验收、流程与坑、待用户定的几处。写这份时逐个核过下面提到的文件与符号;行号会漂,按符号名找。

> 第 2 批实际做的与第 3 节写的有两处不同:①浮窗没有加「有问题等你答」这一形态,桌面提醒用 ADR-0062 的 toast(`ask_user` 声明 `toast: "想问你:{question}"`);②放行中心的接线名变了:`ApprovalCoverHookup` → `ComposerCoverHookup`、`WaitingApprovals` → `WaitingCover`(席位泛化,`CoveringCard` 枚举审批卡 / 问卡),`ToolResult.isApprovalWithdrawn` → `isWithdrawn`。新文件:`Sources/Session/QuestionCenter.swift`、`Sources/Session/AskUserTool.swift`、`Sources/Vela/Chat/QuestionCover.swift`、`Tests/SessionTests/AskUserTests.swift`。

## 0. 开工前必读与铁律

1. 先读 `AGENTS.md`、`.zcode/skills/vela-workflow/SKILL.md`;改界面再读 `.zcode/skills/vela-ui/SKILL.md` 与 `DESIGN.md`。与自带说明冲突时以它们为准。
2. 再读 `docs/ideas/tool-cards.md`、`docs/adr/0060-approval-card-press-only.md`、`CONTEXT.md`「确认门控」与「对话窗口」两条。
3. 第 2、3、5 批都有一半落在 Mac 端 harness(工具、审批与权限)上:**动手前先对照 DSH**(本机 `~/Learn/agents/coding-agents/deepseek-harness`),方案写明「DSH 怎么做(到文件与函数)、Vela 现在怎么做、照搬哪些、哪里有意不同、系统自带或别家有没有更简单的做法、大概多少代码」。对照只写 harness 那一半,界面那一半不必硬凑。DSH 的行号会漂,按符号名找。没有这份方案不写代码。
4. 每批一个工作树:`git feat <name>` → 在 `.worktree/<name>` 里改 → `git feat-done <name>`。主检出不提交。
5. 重活排队:`swift build` / `swift test` / `git feat-test` / `git feat-done` 自己排,ZCode 里直接敲 `swift` 要加 `git queue`;外面别套 `timeout`。
6. 临时文件一律放所在工作树的 `.build/tmp/`;测试的临时目录走 `TestTempRoot`(`Tests/TestTempRoot/`),不写 `/tmp` 与系统临时目录。
7. 流程规矩以 `AGENTS.md`「开发流程」为准(2026-12-30 砍短过,下面是要点):小改不组队,主会话一个人做完;流程照 Ruflo(查记忆、路由、登记,大改才用它的组队);**大改才派评审**——一个代理、只一轮,只有「必须修」拦合并(丢数据、泄露、崩溃、主要用法不能用、越权,要有跑过的复现或照代码讲得清怎么出事),其余的记进 `docs/ideas/open-items.md` 合并后再说,门禁红了修掉直接合;默认不派评审时自己把完整 diff 读一遍就算评审过。这几批里第 2 批(给 agent 加新能力、动审批席位)、第 3 批(改 `ToolResult` 的公开字段与投影缓存格式)、第 4 批(改契约)、第 5 批(安全)多半算大改;只改文档、界面样式不算。动手写起一小时还没合并,砍到能用的最小版先合,剩下的另开分支。
8. 决策记录(`docs/adr/`)的编号:选号前先查各在跑分支占了哪些(`git ls-tree --name-only <分支> docs/adr/`),合并前再查一次 develop;撞号按「先提交的留着、后提交的改号」。写这份时 develop 上最大是 0061。
9. 用中文交流;对用户说功能名和人话,汇报带「现状 → 改后」。
10. 开工前用 Ruflo 的 `memory_search` 查记忆;收尾把非显而易见的结论用 `memory_store` 写回(namespace `patterns`)。
11. **测试写最小的**:新能力先做出来,做完补一条核心测试(删掉它,哪种用户看得出的回归会漏——答不上来就不写);界面、文案、样式不写测试,只修被这次改动弄红的;不为测试另起测试设施。**跑测试按次算,一个任务默认不超过三次**:写的时候不跑;一批改完先自查(读完整 diff、对一遍类型和名字),再跑自己写或改的那几条(`swift test --filter`,在 worktree 里跑);合并前不单独跑 `git feat-test`,`git feat-done` 的门禁跑的就是它。下面每批列的「测试」都是候选,不是都要写。

## 1. 已经定了的(不要重新讨论)

用户 2026-12-30 原话:「给 Vela 的 tools 加面板选择, 比如单选多选, webview, 还有什么我们脑暴一下」「审批卡应该覆盖在 Composer 上, 有审批不允许发送信息」;追问后定「对, 只能点击」。

两类卡:

| | 问你的卡 | 工具卡 |
|---|---|---|
| 等你吗 | 等,答完模型才继续 | 不等,看完就过 |
| 摆在哪 | 盖住输入卡片(与审批卡同一个位置) | 消息列表里,这一轮的过程区 |
| 这时能发消息吗 | 不能:打字发不出;语音与手机的话攒着,答完再读 | 能 |
| 例子 | 审批卡、单选卡、多选卡、填空卡、网页面板 | 日程、待办、搜索结果、跑命令 |

不变的规矩(ADR-0060):

- **卡只能按掉,不能说出来**。任何来源的文字(语音识别结果、打字、手机发的话)都不答卡。答卡只有按钮;不想做了点「拒绝」或按一下热键 / Esc(停这一轮,没读的话作废)。
- 卡挂着时来的话攒在收件口的插队格,点了允许或拒绝之后才读。话先到、调用后到的照旧不弹卡、先读话(`yields`)。
- 「语音答卡」「卡上加输入框打允许」不做;对话窗口里不挂 Enter / Esc 快捷键(`Sources/StatusSurface/GateButtons.swift` 文件头写了理由)。
- 抽象(用户提的):每个工具一张卡,卡上「拦截 / 查看」两个参数。「查看」与「拦截·问人」做成工具目录上的声明;「拦截·放行」留在规则链。

第 1 批已经做了的:去掉 `MainAgentRunner.receive()` 里替用户答卡的那一行;删了 `TaskCardApprover.withdraw(taskID:)` 与 `Outcome.withdrawn`;审批卡上加了 `ParkedWordsNote`(「你说的「…」等这张卡答了再读」)。真机上没核过。

## 2. 代码地图(实现要碰的地方)

### 2.1 工具协议

- `Sources/AgentCore/Tooling.swift`:`ToolParam`(只有 `type` / `name` / `description` / `required`,type 只有 string / number / boolean)、`ToolSpec`(name、description、parameters、needsFreshObservation、runsConcurrently)、`ToolCall`(arguments 是 `JSONValue`,有 `string` / `number` / `bool` 取值器)、`ToolResult`(ok、detail、image、effect;自定义 Codable,新字段要用 `decodeIfPresent`)、`ToolExecuting` 协议(specs / execute / prepare / refusalBeforeGate)。
- 给模型的 schema 在 `Sources/AgentCore/SessionRequestAssembly.swift` 里拼(`for parameter in spec.parameters` 那段):每个参数只有 `type` 与 `description`。**没有 enum、没有嵌套**。
- 先例:`Sources/MCPServer/MCPToolProjection.swift` 把 MCP 工具的嵌套参数压成一个 JSON 文本参数、enum 并进 description。新工具的参数照这个口径保持扁平。
- 工具结果进会话事件 `tool/result`(`Sources/SessionCore/SessionEvent.swift` 的 `ToolResultData`;入账在 `Sources/AgentCore/AgentLoop.swift` 的 `put(.toolResult(…))`)。

### 2.2 主 Agent 的工具怎么装配

- `Sources/Vela/MainAgentTools.swift`:`MainAgentTools`(`init(kinds:board:port:memory:skills:todo:makeTaskID:)`),`specs` 在 `SpecBox` 里;待办工具的注入方式是现成的样板(`let todo: (any TodoStoring)?`)。
- 工具名都在 `Sources/Session/MainAgentPrompt.swift` 的 `enum MainAgentToolName`(一串静态字符串 + `all: Set<String>`);系统提示词正文也在这个文件(`static let text`、`mountedNote`、`calendarNote`)。
- 拼装:`Sources/Vela/AgentAssembly.swift` 的 `mainLocalTools(own:execution:schedule:todo:calendar:)` 用 `CombinedTools` 把它们合起来;各块在 `Sources/Vela/AppEnvironment.swift`(约 557–578 行:`scheduleTools`、`todoTools`)与 `Sources/Vela/Calendar/CalendarAssembly.swift` 里建。运行中换配置走 `MainAgentRunner.replace(_:makeTools:)`,新增的工具块要在这条路上也接上。
- 规则链(「拦截·放行」):`Sources/AgentCore/Rules/*Rule.swift` + `GateChain` / `GatedExecutor`;主 Agent 的执行器链在 `Sources/Session/MainAgentRunner+Desktop.swift` 的 `executorChain`;它调 `approver(for:yields:)`(定义在 `Sources/Session/TaskCardApprover.swift`)。

### 2.3 审批这一路(第 1 批之后的样子;问卡要沿用)

- `Sources/AgentCore/Approving.swift`:`Approval`(denied / allowed / always / withdrawn / expired / recheck)、`ApprovalRequest`、`Approving` 协议。
- `Sources/Session/TaskCardApprover.swift`:`@MainActor` 的 `ObservableObject`。`pending: [Pending]`(按请求编号寻址)、`answer(requestID:decision:from:)`、`ask(_:yields:)`、`present` / `settle` / `flush` / `close`、按任务排队的 `queues`、`onPending` / `onSettled`、`panelChanged()`(浮窗出不出按钮)、`waitingCount`。**问人中心照这个类的形状写。**
- `Sources/Vela/Chat/ApprovalCover.swift`:`ApprovalCoverHookup`(盖在对话窗口内容上的接线;用 `overlayPreferenceValue(ComposerCardAnchorKey.self)` 按输入卡片的位置定位)、`WaitingApprovals`(观察放行中心)、`ApprovalCoverLayer`(左右边、底边与输入卡片对齐,内容多往上长,离窗口顶留 `ComposerPopup.room`)、`ApprovalCover`(卡本体:卡头、`GateReasonText`、`GateScopeText`、`ParkedWordsNote`、`ApprovalButtons`)、`ClickGrace`(新换上来的按钮 600 毫秒不接点击)。
- `Sources/Vela/Chat/ChatView.swift`:`inputCard(isCovered:)` → `ComposerCard`;`ComposerCard.send()` 里 `guard approvals?.pending.isEmpty != false`;`parkedWords()` 从 `feed.messages` 倒着找第一条 `mark == .pending` 的用户消息。`Sources/Vela/Chat/ChatInputField.swift` 的 `Coordinator.setCovered`(盖着时输入框不可选中、不收键盘)。`Sources/Vela/Chat/ChatWindowController.swift` 里另有两处看 `approvals.pending`(约 73、94 行),席位泛化时一起改。`Sources/Vela/Settings/PreviewChatSections.swift` 的 `PreviewApprovalCover` 用了同一个接线(设置里的「界面预览」)。
- 卡的零件在 `Sources/StatusSurface/`:`GateCardParts.swift`、`GateButtons.swift`、`ScreenReader.swift`;输入卡片下拉单的行样式在 `Sources/Vela/Chat/ComposerPopup.swift`(`ComposerPopupShell`、`ComposerPopupTitle`、`MenuRowHighlight`)与 `ComposerMenuList.swift`。设计规范:`DESIGN.md`、`docs/design/approval-card.md`、`docs/design/chat-window.md`「审批卡」一节。

### 2.4 消息列表(工具卡要落的地方)

- `Sources/Session/ChatFeed.swift`:`ChatFeed.Kind`(user / assistant / tool(callID, name, summary, status) / notice / eventLabel / task),`InputMark`(pending / unprocessed / unsent),`Message`。
- `Sources/Session/ChatProjection.swift`:从会话事件折出消息——`tool/call` 来了加一行 `.tool`(summary 取调用参数),`tool/result` 来了改状态。`ChatFeed.Kind` 是 Codable(投影缓存会落盘),给它加字段要保证旧缓存读得回。
- `Sources/Vela/Chat/ActivityLine.swift`:`ActivityText`(动作、说明、图标表 `symbols`——日程、待办、定时还没有专门图标,联网的搜索与读网页已有)与 `ActivityLine`(一行)。`Sources/Vela/Chat/TaskStepLine.swift`:`TaskStepLine`(点开用 `actions.stepDetail(journalID, callID)` 读 `TaskStepRecord`)、`TaskStepList`。`Sources/Vela/Chat/ChatToolGroups.swift`(连着的调用合组)、`ChatTurns.swift`(按轮排;跑完过程收起只留最终回复)。`Sources/Vela/Chat/TaskCardRow.swift` 开头的 `ChatTaskActions`(对话窗口拿到放行中心、停止、读步骤全文、读用量的动作包)。
- `Sources/Vela/Chat/ChatView.swift` 的 `row(_:)`:`.tool` 走 `toolRow` → `TaskStepLine`;有卡的工具调用要从这里分出去画卡。

### 2.5 状态浮窗与语音

- `Sources/StatusSurface/PublicAPI.swift`:`SessionPhase`(idle / dictating / thinking / awaitingApproval(ApprovalWait) / speaking / error / notice)、`ApprovalWait`、`GateChoices`、`StatusPresenting` 协议(`show(_:)`、`gateChoices`、`showHeard`、`announceError`)。实现与来源排序在 `StatusPanelController.swift`、`CaptionSurface.swift`、`StatusArbiter.swift`(「放行 > 收音 > 主 Agent > 干活 Agent 重试 > 空闲」)。
- 语音开的轮念回复:`Sources/Session/MainAgentRunner.swift` 的 `conclude(_:)` → `status.show(.speaking(text:))` + `tts.speak(...)`;`turnSpeaks` 只在用户语音开的轮为真。读屏只念一次的地方:`Sources/Vela/TaskPanel/ApprovalAnnouncer.swift`。

### 2.6 手机(第 4 批)

- 契约 `proto/vela/remote/v1/`:`approvals.proto`(`ApprovalService.Watch` / `Answer`,`ApprovalRequest`、`ApprovalOutcome`)、`conversation.proto`(`message ToolCall`,工具行怎么下发)。改了要跑 `scripts/gen-proto.sh`,`Sources/RemoteBridgeProto/` 不手改;**契约与两端在同一个提交里改**(ADR-0036)。
- Mac 端:`Sources/Vela/Remote/PhoneApprovalSource.swift`(`wired(approvals:ledger:)`、按请求编号推挂出与结局)、`Sources/RemoteBridge/RemoteApprovalService.swift` / `RemoteApprovalSource.swift`。
- Android:`android/app/src/main/kotlin/com/gaozimeng/vela/android/approvals/ApprovalCenter.kt`、`net/ApprovalStream.kt`、`ui/ApprovalActions.kt`、`service/NotificationAnswers.kt`、`ChatPage.kt`(对话页;放行卡盖着输入条的那一叠)。截图基线怎么重录见 `.zcode/skills/compose-ui-testing-patterns` 与门禁输出;改了哪个 Compose 组件就把画到它的 `@Preview` 与截图测试找全再录。

### 2.7 测试设施

- `Tests/SessionTests/WorkerTestSupport.swift` 的 `ControlledModel`(按剧本回复;`holding:` 扣住第 n 次请求、`release(_:)` 放开;`waitForRequests(_:)`)。
- `Tests/SessionTests/ApprovalYieldsTests.swift` 是现成的测试台(`rig`、`typed`、`waitForCard`、`decide`、`settle`、`gateOutcomes`),`ApprovalTestSupport.swift`、`ApprovalWaitingTests.swift` 是放行中心的;`Tests/VelaTests/PhoneApprovalSourceTests.swift` 有手机源的 `Rig`;`MainAgentNodeTests.makeRig` 是带事件总线的整机台。
- `TestWaits`(`untilOnMain`、`bounded`、`finished`;等的是「这一遍做完的标志」,别 `Task.sleep` 硬等)。

### 2.8 DSH 对照(已核过,照这个写方案)

- 提问工具:`packages/interaction/tool-ask-user/src/index.ts`(`apply` 里用 `defineTool` 注册 `ask_user_question`;参数是 `questions` 数组,每题 `id` / `question` / `header` / `options[{label, description}]` / `multi_select`;结果渲染成紧凑 JSON),`src/timed.ts`(`registerTimedAskUser`:到点没答回 `{ pending: true, callId }`,问题留着以后答)。
- 问答词汇:`packages/interaction/user-questions/src/index.ts`(`UserQuestionService.ask` / `askTimed`,答案 `selected: [String]` + `custom`)、`src/types.ts`(`AskUserQuestionItem`、`AskUserQuestionAnswerItem`、`AskUserQuestionIntent`——审批这一种写明「固定动作、不收自由文字」)、`src/projection.ts`。
- 客户端:`packages/client/ui-user-questions/src/client/QuestionComposer.tsx`(`QuestionComposer` 是接管路由,`QuestionFlow` 是卡片:单选点一下进下一题、多选打勾、「其他」、跳过、翻页、推荐项预选 `parseRecommendedLabel`、可缩成一条)、`draft-store.ts`;输入框位置 `conversation.composer` 是 chain 插槽(`packages/client/ui-conversation/src/client/apply.ts`,`'conversation.composer': { kind: 'chain' }`),审批注册在 `packages/client/ui-approval/src/client/contract/slots.ts`(`PendingApproval`)。接管期间没有输入框。
- 回答下方的操作卡:`packages/interaction/action-cards/src/{index,projection,fence,types}.ts` + `packages/client/ui-action-cards`。
- 工具展示卡:`docs/subsystems/tools.zh.md`「工具展示 UI 词汇」。`presentCall` / `presentResult` 是 `ToolDefinition` 上的可选钩子,定义在 `packages/core/tools/src/schema.ts`(声明在 `contracts.ts`);`packages/core/tools/src/presentation.ts` 负责把卡渲染成视图。带类型标签,只展示不带按钮。
- 内嵌网页与选目录它各有、但不在提问通道上:`packages/client/ui-sidebar-browser`(右侧栏浏览器)、`packages/client/ui-directory-picker-native` / `-browse`。没有的:问人式的网页面板、指点面板、语音这一路。

## 3. 第 2 批:问人的工具与选择卡

目标:主 Agent 拿不准时能停下来让你选;选择卡盖住输入卡片,答完落回消息里。粗估 700–900 行加测试。

**工具**(名字待用户挑,暂定 `ask_user`;`MainAgentToolName` 加一项、`all` 集合跟上):

- 参数全扁平,不动 `ToolParam`:`question`(必填)、`options`(一行一个「标签 | 说明」;不给就是自由回答)、`multi_select`(可选)、`header`(可选)、`detail`(可选)、`timeout_seconds`(可选)。
- 回给模型:选了什么——`{"selected":[…],"custom":"…"}` 的紧凑 JSON;用户跳过——「用户跳过了这个问题」;到点没人答——「等了 N 分钟用户没有回答」(**不算同意**,DSH 同口径);运行被停不回。选项超过 8 个、或 `multi_select` 没给 `options`,回参数错误让模型改。
- 只给主 Agent:干活 Agent 没人答,不给这个工具(DSH 对子代理是 `DELEGATED_CALLER`)。三档权限都能用,问问题不是动作。
- 系统提示词加一段「什么时候问」:拿不准、且做错了代价大才问;能自己定的自己定、在回复里说明;一次只问最要紧的一件;选项 2–5 个、标签短、推荐项放第一个并在标签末尾加「(推荐)」。提示词分段追加的做法照 `MainAgentRunner.systemPrompt(for:tools:)` 现有的几段,别改开头那段(前缀缓存,ADR-0026 第 22 节)。

**问人中心** `QuestionCenter`(放 `Sources/Session`,与 `TaskCardApprover` 同一个形状):`pending: [Question]`(请求编号、问句、选项、多选、小标题、说明、挂出与截止时刻)、`ask` 挂出并等、`answer(requestID:selected:custom:)`、`skip(requestID:)`、到点按「没答」收、运行停止时全收、`onPending` / `onSettled`、一次一张排队。按请求编号寻址,给第 4 批手机留口。

**席位泛化**:把 `ApprovalCoverHookup` 改成「等答席位」——审批卡与选择卡共用同一个位置与同一条规矩,先审批后问卡(或按挂出先后,二选一写明);`ComposerCard.send()` 的 guard、`ChatWindowController` 两处、`ChatInputField` 的盖法都改成看「席位上有没有卡」;`ChatTaskActions` 多带一个问人中心;`PreviewChatSections` 的样例跟上。

**选择卡的样子**:卡头(「等你选」徽标 + 谁在问);问的话;`detail`(先纯文本);选项行(单选点一下就交、多选打勾再点「确定」);「其他」一行输入框(这是卡自己的输入,不是发消息);「跳过」;推荐项去掉「(推荐)」后缀、打「推荐」标;一行放不下截尾、悬停看全;卡高到顶时选项区内滚、按钮常在(做法同审批卡的 `GateReasonText`)。只用 `DesignTokens` 与 `SurfaceColors`,行样式照 `ComposerPopupShell` / `MenuRowHighlight`。

**浮窗与语音**:`SessionPhase` 加一种「有问题等你答」(只写一句、不出按钮),`StatusArbiter` 里与放行同级;语音开的轮,卡挂出来时念一次问句(`conclude` 那条路),读屏念一次。

**答完的记录**:第 2 批先让工具行写「已问用户:<问句>」,答了什么在第 3 批的问答记录卡里补;两批互不依赖。

**测试(候选,按第 0 节第 11 条挑核心的)**:最该有的一条是运行器的「卡挂着时来的话不动卡,点了之后读」(照 `ApprovalYieldsTests` 的写法),再加回喂给模型的 JSON 一条;其余是候选——问人中心(挂、答、跳、到点、停止、排队、编号不对)、语音与手机来源、话先到让路、`send()` 的 guard、工具 schema。提示词原文有测试盯着,改了提示词把弄红的那条修绿。

**真机验收**:① 对它说一件拿不准的事,选择卡盖住输入卡片;② 卡挂着时按住热键说话,卡不动、那句话标「待处理」;③ 点一个选项,同一轮接着做;④ 点「跳过」,模型按它自己的假设往下走并在回复里说明;⑤ 语音开的轮,浮窗写「有问题等你答」并念出问句。

## 4. 第 3 批:工具卡

目标:每个工具调用在消息里至少一行,日程、待办、联网搜索、跑命令四种升级成结构卡;卡上的按钮点了等于替用户发一句话。粗估 500–700 行。与第 2 批互不依赖。

**数据**:`ToolResult` 加 `card: ToolCard?`(自定义 Codable 用 `decodeIfPresent`,旧记录读回是 nil)。`ToolCard` 是枚举:`event`(标题、开始、结束、是否全天、日历名、事件标识)、`todo`(编号、标题、到期、优先级、做完了没)、`links`(标题 + 网址,最多几条;`Sources/WebAccess/WebAccess.swift` 的 `WebHit` 已有 `title` / `url`)、`command`(命令、退出码、输出截断)、`question`(问句 + 答,给第 2 批补记录卡)。

**谁给**:`Sources/Vela/Calendar/CalendarTools.swift` 与 `CalendarWriteTools.swift`(`.event`)、`Sources/Vela/Todo/TodoTools.swift`(`.todo`)、`Sources/CommonTools/WebTools.swift`(`.links`)、`Sources/CommonTools/RunScriptTool.swift`(`.command`)。只在这些工具回结果的地方顺手给,别的工具不动。

**怎么到界面**:两条路——`ChatProjection` 从 `tool/result` 把 `card` 放进 `ChatFeed.Kind.tool`(加关联值;`Kind` 是 Codable,旧缓存缺字段要能读回),或者照 `stepDetail` 的路子点开再读。推荐第一条(卡要一直露着),实现者核过投影缓存的兼容再定,ADR 里写理由。

**画面**:`ChatView.row` 的 `.tool` 分支——有卡画 `ToolCardView`,没卡照旧 `ActivityLine`。卡上的按钮:「取消这条日程」「勾掉待办」点了等于替用户发一句对应的话给主 Agent(走对话窗口的发送入口,不直接调工具、不绕过审批);「在日历中打开」怎么从事件标识打开系统日历,实现时查 EventKit,查不到就换成「复制标题与时间」。`ActivityText.symbols` 补上日程、待办、定时的图标。这一轮跑完过程收起时卡跟着收(先这样,看过样子再定要不要留在外面)。

**手机**:第 3 批不动契约,手机照旧一行;第 4 批再给 `conversation.proto` 的 `ToolCall` 加字段。

**测试(候选,按第 0 节第 11 条挑)**:最该有的一条是「旧日志没有 `card` 读得回」(动了数据的存取格式),再从四种工具回的 `card` 内容里挑一种;投影进消息看情况。界面不写测试,只修被弄红的。

**真机验收**:① 让它建一条日程,消息里出日程卡(标题、时间、日历);② 卡上「在日历中打开」打开系统日历;③ 搜一次网页,出链接卡;④ 跑一条命令,出命令卡、输出折叠;⑤ 别的工具照旧一行。

## 5. 第 4 批:手机上答题与工具卡

契约与两端同一个提交:新建 `questions.proto`(`Watch` / `Answer(selected, custom)` / `resolved`,照 `approvals.proto` 的形状与「先到者生效、按请求编号寻址」),Mac 端照 `PhoneApprovalSource` 写一个源,Android 照 `ApprovalCenter` / `ApprovalStream` 写答题中心与单选多选的 Compose;`conversation.proto` 的 `ToolCall` 加卡片字段,手机画出卡。跑 `scripts/gen-proto.sh`;gradle 测试在 `android/` 下跑,`JAVA_HOME` / `ANDROID_HOME` 见 `vela-workflow`;手机要手动 `adb install -r` 才看得到。这一批落在 Android 与界面,方案里不必写 DSH 对照,只有 Mac 端服务那一半要。

## 6. 第 5 批:网页面板(先出方案,评审过了再写)

用途:把一张网页开在面板里让用户亲手做——登录、验证码、人机验证、付款、只有他会填的表;做完点「好了」,模型接着干。安全面最大,**开工前单独出方案,先交 `security-architect` 看过**。方案至少写清:工具参数(`url`、`purpose`、`host`、时限);只许声明的域名(跳转跟不跟、跟到哪算出界);面板顶上常显真实域名;不给网页任何通向原生的桥(无 JS bridge);禁 `file://`;模型只拿到「用户说做完了 / 取消了 / 到点」,不读网页内容;提交类动作只能用户亲手点。Vela 现在不带沙箱(`.kit/sign.sh` 支持 `--entitlements`,但 `scripts/build-app.sh` 没传),系统的 `WKWebView` 可以直接用;`NSViewRepresentable` 的视图在离屏渲染里画不出来,真机核。DSH 的 `packages/client/ui-sidebar-browser` 可参考。

## 7. 坑(都是这几天踩过的)

- `TestWaits.untilOnMain` 别等「恰好第 n 次」,几次请求可能在同一拍里连着发出;等「≥ n」或等运行收尾。断言条数之后别硬取下标(Swift Testing 里崩一次整个测试进程都没了)。
- 后台跑测试别把输出管进 `| tail`:退出码成了 tail 的,红着也报 0。
- `git feat-test` 按调用关系圈测试,可能漏掉改动最终形态的那条;提交前把改过的测试文件单独跑一遍。
- 评审代理可能往工作树里插临时探针;改同一个文件前先 `git status`。
- 停掉排队里的命令后,600 秒内同一工作树重排会回到原位。
- 合并前用 `git merge-tree --write-tree develop <分支>` 模拟三方合并;别的会话在并行往 develop 合。只动文档的 `git feat-done` 测试不跑,但收尾照样排全机队、重建、装机、重启 Vela(只有干跑 `VELA_HOOK_DEBUG=1` 且只动文档时才免排队,见 `.githooks/feat-done.sh` 的 `needs_queue`)。
- 子代理撞上 ZCode 的用量上限会突然停,工作树里的改动都在:接手核过 diff 再继续,评审仍可发给原代理续。
- DSH 引用按符号名找,行号对着旧提交。

## 8. 待用户定的(开工不必等,按推荐先做,汇报里列出来)

| 事项 | 暂定 | 备选 |
|---|---|---|
| 问人的工具名 | `ask_user` | `ask_choice` / `pick` |
| 盖住输入卡片的那类卡叫什么 | 问卡 | 等答卡 / 选择卡 |
| 审批卡上那行提示 | 你说的「…」等这张卡答了再读 | 「…」先记着,答完这张卡再读 / 你刚说的「…」还没读,答完这张卡就读 |
| 提问默认等多久 | 与审批同一时限(30 分钟),模型可用 `timeout_seconds` 调短 | 更短(如 5 分钟),到点让模型先按假设往下走 |
| 席位上审批与问卡谁先 | 先审批 | 按挂出先后 |
| 过程收起时工具卡留不留在外面 | 跟着收 | 日程、待办两种留在外面 |
| 席位泛化时干活卡上的那行提示 | 维持现状 | 只出在主 Agent 自己的卡上,或措辞改成「先记着」 |

## 9. 相关文档

`docs/ideas/tool-cards.md`(需求与分批)· `docs/adr/0060-approval-card-press-only.md`(卡只能按掉,含评审留下的三条)· `docs/adr/0021-chat-window.md` 第 13 条(审批卡盖在输入卡片上)· `docs/adr/0025`(权限档与始终允许)· `docs/adr/0026`(循环与一步多调用)· `docs/adr/0036-remote-bridge.md`(手机遥控与契约)· `docs/adr/0037`(主 Agent 走同一条放行链)· `CONTEXT.md`「确认门控」「对话窗口」「收件口」「插队 / 排队」「步边界」· `DESIGN.md` · `docs/design/approval-card.md` · `docs/design/chat-window.md`。
