# 问用户的工具与问卡:主 Agent 拿不准时停下来让用户选

> 2026-12-31 修订(方案,未开工):桌面不再只出一句 4 秒的提示,浮窗上直接能选、能写;手机也能答。见 ADR-0070,它盖过下面第 8 条与「没做的」第 1、3 条。实施之前,下面写的仍是代码的现状。

2026-12-31。用户原话(2026-12-30):「给 Vela 的 tools 加面板选择, 比如单选多选」;开工时又说「审批卡有 panel 在桌面显示,我觉得提醒也应该有,可以加一个通用 toast…比如选择」。需求与分批在 `docs/ideas/tool-cards.md`,交接文档 `docs/agents/handoff-tool-cards.md` 第 3 节。对照过 DSH。

## 背景

Vela 此前没有任何「问用户」的工具:主 Agent 拿不准时只能在回复里写一句问话、整轮结束,用户再答一句开新一轮。审批卡那一套已经稳定——放行中心 `TaskCardApprover` 一次一张、盖住输入卡片(ADR-0021 第 13 条)、卡只能按掉、挂着时来的话攒着答完再读(ADR-0060)、话先到调用后到的让路。

## DSH 怎么做

- 工具:`packages/interaction/tool-ask-user/src/index.ts` 的 `ask_user_question`——一次可带几道题(`questions` 数组),每题 `question` / `header` / `options[{label, description}]` / `multi_select`;`execute` 调 `ctx.userQuestions.ask`,卡住直到客户端回话;结果 `render` 成紧凑 JSON(`{answers:[{id, selected:[…], custom}]}`)。推荐项靠标签尾缀「(Recommended)」,说明里写「放第一个」。另有计时模式(`src/timed.ts`):到点没答回 `{pending:true}`,问题留着以后答。
- 客户端:`packages/client/ui-user-questions/src/client/QuestionComposer.tsx` 接管 `conversation.composer` 插槽(`packages/client/ui-conversation/src/client/apply.ts`),接管期间没有输入框;单选点一下进下一题、多选打勾、「其他」自己写、可跳过。
- 词汇:`packages/interaction/user-questions/src/index.ts`(`ask` / `askTimed`),`src/types.ts` 的 `AskUserQuestionIntent` 把「审批」单列一种(固定动作、不收自由文字)。

## Vela 现在怎么做(本篇之前)

没有问人的工具;审批卡与放行中心如上;浮窗有一路「告知」(`StatusArbiter.inform`,ADR-0062 起工具可声明 toast)。

## 决定(2026-12-31,按交接文档第 3 节与用户的补充做)

1. **工具 `ask_user`**(`Sources/Session/AskUserTool.swift`):参数扁平——`question`(必填)、`options`(一行一个「标签 | 说明」,2–5 个;不给就是自由回答)、`multi_select`、`header`、`detail`、`timeout_seconds`。不过放行链,三档权限都能用;只给主 Agent,只读规划档也照给(`MainAgentToolName.all`)。选项超过 8 个、或 `multi_select` 没给 `options`,回参数错误让模型改。
2. **回给模型**:选了——紧凑 JSON `{"selected":[标签…],"custom":"自己写的"}`(自由回答只有 `custom`);跳过——「用户跳过了这个问题,没有回答(不算同意)。按你自己的判断往下做,在回复里说明」;到点没人答——「等了 N 分钟用户没有回答(不算同意)…」。运行被停不回(这一轮按停止收尾)。
3. **问人中心** `QuestionCenter`(`Sources/Session/QuestionCenter.swift`):照放行中心的形状——一次一张、按请求编号寻址、`ask` 挂出并等、`answer(requestID:selected:custom:)`、`skip(requestID:)`、到点按没答收、运行被停立即收;`onPending` / `onSettled`。默认时限与放行同 30 分钟,模型可用 `timeout_seconds` 调短。
4. **席位泛化**:盖住输入卡片的位置不再只给审批卡——`CoveringCard` 枚举(审批卡 / 问卡),`ComposerCoverHookup` 先审批后问卡;发送的 guard、拖放与大图能不能开、输入框盖不盖,四处都改成看「席位上有没有卡」(`ChatTaskActions.covered`)。
5. **卡只能按掉,与审批卡同一条规矩**:卡挂着时来的话攒着(标「待处理」)、卡不动、答完才读;卡上也出「你说的「…」等这张卡答了再读」。话先到、调用后到的让路(`yields`):不挂卡、按未执行回给模型让它先读新话,同一步里排在后面的调用也不执行,空转识别不往上数(`ToolResult.isWithdrawn` 认放行与问卡两种)。
6. **选择卡的样子**(`Sources/Vela/Chat/QuestionCover.swift`):卡头「等你选」(自由回答是「等你答」)徽标 + 小标题;问的话;补充说明;选项行(单选是圆点、多选是方框;一行放不下截尾、悬停看全;标签末尾的「(推荐)」摘掉、换成「推荐」标);「其他」一行输入框(卡自己的输入,回车:单选直接交、多选留着点「确定」);「跳过」;多选多一粒「确定」。录音时卡头出一粒停止按钮、卡底亮同一片光(同审批卡)。只用 `DesignTokens` 与 `SurfaceColors`,行样式照输入卡片弹出的下拉单。
7. **系统提示词**:接在最后一段「问用户说明」(拿不准、且做错了代价大才问;能自己定的自己定、在回复里说明;一次只问最要紧的一件;选项 2–5 个、推荐项放第一个)。开头那段不动(前缀缓存,ADR-0026 第 22 节);工具清单里没有 `ask_user` 时不接。
8. **桌面提醒**:不新加浮窗形态,用 ADR-0062 的 toast——`ask_user` 声明 `toast: "想问你:{question}"`,调用时浮窗出一句。语音开的轮另把问句念一次(`MainAgentRunner.questionAsked`),念完回到「等你回答」。

## 照搬哪些、哪里有意不同

- 照搬 DSH:工具名与口径(一次问一句、选项带说明、多选开关、推荐项放第一个靠尾缀标)、结果紧凑 JSON 的形(`selected` + `custom`)、卡接管输入框位置、跳过不算答、问答与审批是两套(它的 `AskUserQuestionIntent.approval` 也把审批单列)。
- 有意不同:
  - **一次一题**,不做多题翻页(往后排);**一直等**,不做计时版(到点按没答收、模型按假设往下做,与它计时版的思路同、但没有「问题留着以后答」)。
  - **参数扁平**:`ToolParam` 只有 string / number / boolean、没有嵌套与枚举,`options` 压成多行文本(同 MCP 工具的压法,`MCPToolProjection`)。
  - **不加 Enter / Esc 快捷键**(与审批卡同一理由,`GateButtons.swift` 文件头);「其他」输入框的回车是输入框自己的提交,不是卡的快捷键。
  - **推荐项的标**:它留「(Recommended)」在标签上;Vela 把「(推荐)」摘掉、另打一个「推荐」标。
  - **让路与攒话**:DSH 接管输入框期间没有别的话进来;Vela 拦不住语音与手机,沿用 ADR-0060 的两条规矩。
  - **语音**:Vela 语音开的轮念问句;DSH 没有这一路。
- 更简单的现成做法:浮窗提醒直接用 ADR-0062 的 toast,不另加 `SessionPhase`;问人中心不再有队列(主 Agent 一次只问一件,循环里调用串行)。

## 没做的(留给后面)

- 手机上答题与工具卡(第 4 批,契约两端同一个提交);`QuestionCenter` 按请求编号寻址是给它留的口。
- 多题连问、计时提问、回答下方的按钮、计划审阅卡、指点面板(`docs/ideas/tool-cards.md`「往后排」)。
- 浮窗上常驻「有问题等你答」:用户 2026-12-30 定了用 toast,没做常驻形态;真机上看过觉得 4 秒不够再议。

## 代价

- 问卡挂着时用户打不了字(与审批卡一样);想补充说明只能点「跳过」或选「其他」自己写。
- 到点没答的时限默认 30 分钟(与放行同),人不在时这一轮会等很久;模型可以用 `timeout_seconds` 调短,提示词里没强制。
- 干活 Agent 的审批卡与主 Agent 的问卡同时有时,先出审批卡,问卡等审批答完才露出来。

## 验收

① 对它说一件拿不准的事,选择卡盖住输入卡片,浮窗出「想问你:…」;② 卡挂着时按住热键说话,卡不动、那句话标「待处理」;③ 点一个选项,同一轮接着做,消息里的工具行写「已问用户 …」;④ 点「跳过」,模型按它自己的假设往下走并在回复里说明;⑤ 语音开的轮,浮窗念出问句;⑥ 卡挂着时话先到、调用后到的不挂卡(有测试);⑦ 卡挂着时来的话不动卡、点了之后读(有测试);⑧ 跳过如实回给模型(有测试)。真机部分都还没核。

## 估算

产品代码约 520 行(`QuestionCenter` 140、`AskUserTool` 130、`QuestionCover` 170、席位泛化与接线 80),测试约 100 行。

## 实施记录

- 分支 feature/ask-user-card(在 feature/tool-toast 合并之后开工,依赖它的 `ToolSpec.toast`)。`ToolResult.isApprovalWithdrawn` 改名 `isWithdrawn`,放行与问卡两种让路都认。
