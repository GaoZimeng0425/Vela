# 待办面板与「交给 Vela」:一扇不夺焦的悬浮面板,待办一点交主 Agent 派活

2026-12-30 立方案。这是 ADR-0052 的第二、三步:第一步(存取与四个工具)与到点提醒(ADR-0054)都已合并;本篇定面板与交接的做法。需求方向在 `docs/roadmap.md` 第 3 节「待办面板」(141–213 行),与它冲突处以它为准、要改的写明理由——只有一处小改:第 165 行说「点开改优先级与到期日」,这里落成「⋯」菜单(理由见第 5 条)。本篇不写实施记录;实施完在 ADR-0052 末尾补。

## 现状 → 改后

| | 现在 | 改后 |
|---|---|---|
| 看待办 | 只有对话里的 `todo_list` 行与请求尾部的 `<vela:todos>`(只列今天到期与过期的) | 一扇独立的悬浮面板:今天 / 全部 / 已完成三种看法,浮在最前、不成为键盘焦点、点到别处不收起 |
| 勾、改、删 | 只能对 Vela 说 | 面板里点圆圈勾掉、「⋯」里改优先级与到期日、删,删了有撤销条 |
| 开关 | 没有面板 | 菜单栏的菜单 + 用户自录热键(不设默认组合);开着还是关着、摆在哪,重启照旧 |
| 交给 Vela | `dispatch_task` 只能从对话发起;派出去的任务与用户记的待办没有关联 | 待办的「⋯」里「交给 Vela」→ 一件任务出现在看板;两边互相指得到;完成自动勾掉并在对话里说一声;失败或停止的标「没办成」 |

## 动手前定的十四条(都取推荐做法;与需求表不同的写明理由)

1. **窗口壳照任务面板,不照 PanelKit 的穿透面板**。`TodoPanelWindow: NSPanel` 子类,`canBecomeKey / canBecomeMain` 都 false,styleMask 带 `.nonactivatingPanel`、`hidesOnDeactivate = false`、`isMovableByWindowBackground`、首击放行(`FirstClickHostingView`)、位置 `setFrameAutosaveName("VelaTodoPanel")`、层级随置顶开关走(`ChatWindowController.pinnedLevel`,与任务面板同一档)——这一整套 `TaskPanelController.makePanel`(Sources/Vela/TaskPanel/TaskPanelController.swift:170–198)已经把坑都踩过。不选 `StatusSurface/PanelKit` 那扇:它是给「不交互的浮层」的(默认 `ignoresMouseEvents`、自动贴底居中、尺寸跟内容吸附),待办面板要点、要拖、要记位置。玻璃画法照 `DESIGN.md`:窗口级大卡(`GlassCard`,{rounded.window} 30),留白照「卡的留白」那一条。
2. **键盘焦点**:绝不成为 key / main(ADR-0052 第 3 条;干活 Agent 会模拟按键)。代价照任务面板那条写明:面板上的字不能选中复制。
3. **开关、位置与热键**:开合与置顶记在用户默认值(`vela.todoPanel.open`、`vela.todoPanel.pinned`,`TodoPanelSettings` 照 `TaskPanelSettings` 写);位置靠 autosave 名,不另存。热键 `velaTodoPanel` 不设默认组合(与对话窗口热键同法,ADR-0012 那条规矩):`KeyboardShortcuts.onKeyUp` 按下即开关,接线在 `AppEnvironment`(`ChatWindowHotkey.onToggle` 旁边一行);录制控件进设置「热键」页新的一节「待办面板」,校验与 `ChatWindowHotkeyRecorder` 同一套(三个主热键、对话窗口热键、用户亲手录过的指点工具键都拒重);菜单栏下拉(`AppMenu`)与主菜单(`MainMenuCommands` 的 `CommandGroup(after: .windowArrangement)`)各一个 `TodoPanelMenu`,菜单项上 `.globalKeyboardShortcut(.velaTodoPanel)` 显示组合。**默认关**:没存过设置不自动开——装机后行为不变(与 ADR-0054 第 6 条同一原则);任务面板默认开是因为派出任务就该有地方看,待办面板没有待办时开着只是空表。
4. **三种看法与排序抽成一份纯函数**。`TodoQuery`(Sources/Vela/Todo/ 新文件):今天 = 到期在今天或已过期的加标了「今天做」的,过期的排最前;全部 = 没做完的;已完成 = 做完的;排序沿用 `TodoTools.dueOrder` 的口径(过期最前 → 到期早的 → 没到期按编号)。`todo_list` 工具与面板共用这一份,两处不会说两样(ADR-0052 第 2 条;到期与优先级的文字都用 `TodoDue.describe` 与 `TodoPriority.label` 现有的口径)。
5. **一行一条**。行上:圆圈(点一下勾掉、再点重开;用系统图标的两个状态,不自己画)、标题(备注悬停看全)、优先级、到期文字、「今天做」小标、交接状态(见第 9 条);行尾「⋯」。**改用菜单,不点开行内编辑区**(这是对需求表第 164 行「点开改」的落地解释:面板不夺焦、没有键盘,行内展开要挤掉列表;SwiftUI 的 `Menu` 弹的是鼠标操作的 `NSMenu`,在不成 key 的面板里照常工作)。「⋯」里:优先级(高 / 中 / 低 / 清除)、今天做(开关)、到期日(今天 / 明天 / 后天 / 下周一…周日 / 挑日期… → 面板右沿弹一扇自己的 `DatePicker` 小面板(无边框、不夺焦,不挂 `NSPopover`),鼠标操作,选了即落 / 清除)、交给 Vela(见第 8 条;开着交接时变灰)、删除。删除的撤销见第 7 条。
6. **面板改账:程序直接改,对话里不说一声**。与通知上的按钮同一原则(ADR-0054 第 5 条:用户亲手点的,不过主 Agent、不开一轮):点圈、改、删都直接 `store.modify`。**不往对话里写行**:账变了 `<vela:todos>` 下一轮自然看得到(ADR-0052 第 9 条的现画机制),面板上变化当场看得见,为用户自己刚做的事往对话里添行是打扰;ADR-0054 的按钮也没往对话里说。要刷新,账的写入方得有个广播——**`TodoFileStore.onCommit` 从单个闭包改成小广播**(数组,`addObserver` 式):组装根把到点提醒的重排(现有接线不动)与面板刷新都接上;写不了盘不广播(与现在一致)。
7. **删除与撤销**:「⋯ → 删除」把整条移进 `deleted`(现有结构,编号单调发、不复用,原编号不会被人占),面板底部出一条撤销条:「已删掉 t5 买牛奶 · 撤销」。点撤销把**原条整条放回**(编号不变,从 `deleted` 取回)——与工具那条路(`todo_remove` 的结果教模型用 `todo_add` 原样再加,新编号)并存,面板的路子更好,不占新号。撤销条只显示最近一次删除,新删除替换它,面板关掉即清(`deleted` 记录仍在账里,随时可再恢复);**放回时查一眼看板**:那条若有交接任务且已结束,补一次收尾(见第 11 条)。
8. **「交给 Vela」经对话发起,不由程序直接派**。「⋯ → 交给 Vela」调 `InputEntries.sendTyped` 发一句程序拼的固定话——「把待办 t5 交给 Vela 办:买牛奶」——它在对话列表里看得见,主 Agent 把它当用户的话开一轮,自己挑 `kind`、用 `dispatch_task` 派活。不选程序直接派,三个理由:① 派活要产出句柄,`MainAgentPort.currentHandle` 只有收过输入才有,面板点的那一刻多半没有;② 挑哪种活(路由表里有哪几种干活 Agent)是主 Agent 的事,程序替它挑就是另一套派活逻辑;③ 回执、路由核对、结果转述、「同一件事优先找原任务」都是现成链路,绕开它们要重造。程序直接派的「更简单」只在模型不带编号这一处,第 9 条的兜底把它堵上。
9. **关联由程序记,不靠模型转述**。`dispatch_task` 加可选参数 `todo_id`;`MainAgentTools.dispatch` 里程序验三样(有这条待办、还没开着交接、编号认得出),然后一次做两笔:① 派活事件体加程序写的字段 `todo: "t5"`(与 ADR-0044 的 `by` 同一款:`TaskEventBody.Dispatch` 加可选字段,读不出当没有,不为它丢卡),看板建卡记到 `TaskCard.todoNumber` 上;② 待办条目写上 `handoff`(任务号、派出时刻、结局)。**兜底**:模型忘带 `todo_id` 时,dispatch 执行检查本轮用户的话——面板那句固定话以「把待办 t」开头、句式对得上,就按句式里的编号补上;用户自己打同样的话也算(同一意图)。**兜底只补编号,不造编号**:句式认不出就不记关联,任务照派(见「没做的」)。两边互指的显示:待办行上写「已交给 Vela · t-xxxx(进行中)」(面板从看板查卡现在的列;「没办成」后写「没办成」);任务卡说明之下加一行小字「来自待办 t5」(与「由「…」派出」同一档、同一套名字清洗,`task-card.md` 的先例);Mac 上都不做点击跳转(任务卡「谁派了谁」先例:不能点名字跳过去)。
10. **完成与失败由程序勾、程序标,不由模型**。任务结果那一轮没有用户亲自说的话,来源判定会把 `todo_update` 回绝(`TodoTools.refusesWithoutPerson`)——模型就算想勾也勾不了,所以自动勾必须在程序里。新的 `TodoHandoffCoordinator`(`Sources/Vela/Todo/TodoHandoff.swift`)照 `MemoryArchiver.follow(board)` 的做法:`board.observeCards` + 接上时把已结束的卡扫一遍;卡的 `todoNumber` 对得上待办**现在**的 `handoff.taskID` 才动手(旧任务、重派后的旧号不碰):`completed` → `completedAt` 取卡上 `endedAt`(重放幂等);`failed` 与 `stopped` → 标「没办成」(`handoff.outcome`,时刻取 `endedAt`)——停止也算没办成:任务是用户亲手停的,待办还开着只会让人白等。条目已勾掉或已删的跳过(先读后写,ADR-0054 评审建议 3 同一款)。**在对话里说一声**(`feed.addNotice` 一行,不多开一轮):「待办 t5「买牛奶」已随任务 t-xxxx 完成勾掉」/「任务 t-xxxx 没办成,待办 t5 已标「没办成」」——这是 ADR-0052 第 4 条要的那声;同一时刻任务结果那行也进对话(「任务 t-xxxx 完成 结论:…」,不经收件任务地址,照 `MainAgentNode.swift:150–156` 归主 Agent),两行各说各的事。
11. **没办完之前用户自己动手**:手动勾掉 → 条目已完成,结果回来时协调器跳过(已勾不再动,`handoff` 原样,任务卡照常走完);手动删掉 → 结果回来时没有这条,静默跳过(删是用户自己干的,对话里不再说);从撤销条放回 → 放回那一刻查看板,那件已结束就补一次收尾(补勾或标没办成,规则同第 10 条)。
12. **交出去两次**:开着交接(有 `handoff`、结局为空、看板上那件没结束)时,「⋯」里那一项显示「已交给 Vela」并变灰;对话路 `dispatch_task` 带 `todo_id` 撞上开着交接,工具回「这条已有一件任务在办(t-xxxx)」;任务结束(不管成没成)后可以再交,新关联替换旧的。
13. **提示词与工具说明**。系统提示词不动(派活的规矩照 DSH 的规矩写在工具说明里;`<vela:todos>` 不用改——交接状态不进尾部,模型要看待办有 `todo_list`)。`dispatch_task` 的说明加一句:「用户让你把某条待办交给 Vela 办(或在待办面板点了交给 Vela),kind 与 instruction 照常给,另带 todo_id(待办编号,如 t5);不是待办来的不填。」参数表加一条 `todo_id`(string,可选)。自带帮助不加行:没有新工具名,`MainAgentToolName` 不动,`BuiltinSkillTests` 的对账不受影响。
14. **名单与词条**。`DESIGN.md`:第 399 行名单加「待办面板」——句子改成「不在前台也看得见的面板:状态浮窗、指点工具栏与覆盖窗、任务面板(连同每件任务的小窗)、**待办面板**在 Vela 不在前台时照样显示」,理由段不加新句(待办面板与任务面板同一条:跨应用的状态显示——待办浮在桌面上,随手看随手勾,收起来就没了入口);「界面说明」清单(523 行附近)加一行「- 待办面板 → `@docs/design/todo-panel.md`」;实施时新建该文件,内容照第 506–514 行那份清单逐条落:窗口级大卡与玻璃方子、行的构成与点击区(图标按钮 28pt 那条)、圆圈两态、悬停、⋯菜单、撤销条、三段看法的选择器、空表提示、读屏念法、`scrollFade` 带测试、不写死字号圆角(`DesignLiteralScanTests` 盯着)、深浅两色上屏核过。`CONTEXT.md`:「待办面板」词条改写(见下),加「交给 Vela」一句。`ADR-0052` 末尾留实施记录位置(本篇不写)。

## 对照

- **DSH**:没有这层。它的 `TodoPanel` 是对话输入框上方、由 `todo/write` 事件记录折出来的一份清单(`packages/client/ui-conversation/src/client/skeleton/TodoPanel.tsx:106`;折法 `packages/todo/tool-todo/src/index.ts:161-172`),只属于调用的那个 agent 会话、每轮清空——是 agent 的工作计划,不是用户的待办,没有独立面板,更没有「交给 agent 去做」。可取的只有那条分工:**界面不读工具结果,读同一份状态**——Vela 的面板与工具读同一份 `todos.json`,同一个思路;它把「清单太久没动催一下」也留在工具包里,Vela 已决定不照搬(ADR-0052)。
- **WorkPanel**(样板,只取可借的):浮层同款——`.nonactivatingPanel`、`level = .floating`、`hidesOnDeactivate = false`、`canJoinAllSpaces`、点到别处不收起(`WorkPanel/UI/Panels/BoardPanelController.swift:206-216`);Esc 经 `cancelOperation` 收起。**照搬**:浮在最前、不夺焦、失焦不收、全局热键开关(默认不设组合,`README_CN.md`「悬浮面板」「全局快捷键」两节);一行一条、圆圈勾的形状气质。**不搬**:它的面板能成为 key(要在面板里打字,Vela 第一版不做,ADR-0052 第 3 条),因此它的 **Esc 收起也搬不来**——不成 key 收不到 Esc,而且会话期 Esc 是全局打断键(`SessionEscape`);Vela 用关闭键、菜单与热键开关。贴底居中、宽随屏宽比例是它看板的几何,Vela 是一扇可拖可拉、位置照旧的窗口,照任务面板;颜色玻璃照 `DESIGN.md`,不搬它的暖黑与橙(需求表 172 行已定)。
- **系统自带与别家**:苹果 `panels.md › Best practices` 那条例外(应用不在前台也显示)已写在 `DESIGN.md` 第 399 行,待办面板进名单的理由与任务面板同一条;实施时照 `vela-ui` 技能的规矩同时开 `apple-hig`,用得上的页是 `panels.md`、`menus.md`(⋯菜单)与 `accessibility.md`(20×20 下限、读屏)。PiBot 的「我的待办」有现成形态(自己的面板 + 「交给 Vela」,需求表 145 行调研过),没有可搬的实现;它的待办与日历分家、不写回系统,与 Vela 同一取舍(ADR-0054 那一块已核)。

## 没选的

- **程序直接派**(面板点了就发 `task.<kind>` 事件,不经对话):见第 8 条的三个理由;且绕开对话后用户看不见这句话是怎么变成任务的。
- **模型转述关联**(派完让模型顺手 `todo_update` 记任务号):任务结果那一轮来源判定会回绝它;靠模型记两个编号的对应,丢一次就少一次自动勾。
- **PanelKit 的穿透面板**:默认不吃点击、贴底居中、尺寸吸附——那是状态浮窗与指点工具栏的形态,不是列表面板的。
- **Esc 收起**(WorkPanel 同款):面板不成 key 收不到;会话期 Esc 被打断键占着(会话期连菜单按 Esc 都要让位,`SessionEscape.beginYield`)。
- **行内展开编辑区**:挤掉列表;鼠标菜单在不成 key 的面板里照常工作,够了。
- **点编号互相跳转**(卡上点「来自待办 t5」开面板、待办上点任务号开看板):任务面板的先例是不做(名字只显示);这一步只互指,跳转等真有人要再说。
- **面板上加「新建」输入行**:要在面板里打字就得夺焦,与第 2 条冲突;ADR-0052 已把它列在「以后」(还得配「只在没有干活任务时放开焦点」这类条件)。

## 没做的与已知限制

- **手机端不动**:待办没有;任务卡的「来自待办 t5」不下发——下发要动 proto,按 ADR-0036 得两端同一个提交,以后与手机待办页一起做。
- **兜底句式只认面板发出的那一条固定话**:用户自己打字说「把 t5 交给 Vela 办」时靠模型带 `todo_id`,带丢了就没有自动勾(条目开着,任务结果照常转述,用户手动勾);句式认不出时任务照派、只是不记关联。
- **删了待办、任务还在跑**:完成时静默跳过,对话里不说(删是用户自己干的;撤销放回会补收尾,不删不补)。
- **看板重放**:启动时看板从头重放历史卡,协调器的每个动作都幂等(已勾不动、时刻取卡上的、旧号不碰),重复不产生副作用;但重放期间 `observeCards` 的回调在取件循环上跑,`store.modify` 要快——待办几十条、写一个 0600 的小文件,量级没问题。
- **「交给 Vela」不发往手机**:派出去的任务手机上看板照常显示(现有链路),待办一侧手机没有。
- **真机样子没核过**(与 ADR-0054 同一条说明):从 ZCode 看不到屏;玻璃、深浅两色、菜单与撤销条的样子由用户上机看,实施时照 `vela-ui` 的要求在亮暗两种桌面各看过。
- 面板的默认大小、最小尺寸、行的具体高度:实施时照任务面板列表样式的取值(380×520 一档),在 `docs/design/todo-panel.md` 里定,不进本篇。

## 验收(第二、三步)

① 菜单与热键都能开、关待办面板;重启后开合、位置、置顶照旧;点面板,前台应用不动(不夺焦);② 三种看法的过滤与排序对(今天 = 到期今天或过期 + 「今天做」,过期最前;全部 = 没做完;已完成 = 做完);③ 点圈勾掉、再点重开;「⋯」改优先级、改到期、「今天做」;删除出撤销条,撤销把原编号放回;④ 面板改账后 `todos.json` 变、到点提醒重排(onCommit 广播)、对话里不多出一行;⑤ 「⋯ → 交给 Vela」→ 对话里出现那句话、看板多一张卡、卡上有「来自待办 t5」、待办行上写「已交给 Vela · t-xxxx(进行中)」;⑥ 任务完成 → 待办自动勾掉 + 对话里说一声;失败或停止 → 标「没办成」不勾;⑦ 手动先勾的,结果回来不动;删掉的跳过;撤销放回且那件已结束 → 补收尾;⑧ 开着交接时再交:菜单灰、对话路回「已有一件任务在办」;⑨ 模型没带 `todo_id` 时,句式兜底仍记上关联;模型带了不存在的编号,工具回绝;⑩ 模型带 `todo_id` 撞上开着交接,回「已有一件任务在办」;⑪ 全部测试在假面板工厂与真 `TaskLedger` 喂合成事件上,不拉起窗口、不碰 `~/.vela`(临时账用 TestTempRoot),等待都有上限。

## 估算(按文件;需求表估面板约 800 行、交给 Vela 约 150 行,合计约 950,与此咬合)

产品代码约 940 行:

| 文件 | 行数 |
|---|---|
| `Sources/Vela/Todo/TodoQuery.swift`(新:三种看法过滤与排序纯函数,自 `TodoTools` 抽出共用) | ~70 |
| `Sources/Vela/Todo/TodoHandoff.swift`(新:`handoff` 字段口径、协调器、对话那声、放回补收尾) | ~130 |
| `Sources/Vela/Todo/TodoStore.swift`(改:onCommit 广播、撤销放回、`handoff` 字段) | +60 |
| `Sources/Vela/Todo/TodoTools.swift`(改:`todo_list` 改用 `TodoQuery`,删重复的排序;其余不动) | −20 / +10 |
| `Sources/Vela/TodoPanel/TodoPanelSettings.swift`(新) | ~50 |
| `Sources/Vela/TodoPanel/TodoPanelController.swift`(新:窗口壳、apply、测试口) | ~170 |
| `Sources/Vela/TodoPanel/TodoPanelViews.swift`(新:三段、行、「⋯」菜单、撤销条) | ~300 |
| `Sources/Vela/MainAgentTools.swift`(改:`todo_id` 参数、事件体 `todo`、句式兜底、二派回绝) | +50 |
| `Sources/TaskBoard/`(改:`Dispatch.todo`、`TaskCard.todoNumber`、建卡记上) | +25 |
| 接线:`AppMenu`、`MainMenuCommands`、`AppEnvironment`、`HotkeyCenter`(名称与录制控件)、`HotkeySettingsPage` | +110 |
| `dispatch_task` 说明与参数表 | +10 |

测试约 780 行:

| 文件 | 行数 |
|---|---|
| `Tests/VelaTests/TodoPanelControllerTests.swift`(新:假面板工厂照 `StatusPanelControllerTests`,开关、置顶层、关窗记账、apply) | ~150 |
| `Tests/VelaTests/TodoQueryTests.swift`(新:三种看法、排序口径) | ~110 |
| `Tests/VelaTests/TodoStoreTests.swift`(增:撤销放回编号不变、广播、坏账不广播) | ~90 |
| `Tests/VelaTests/TodoHandoffTests.swift`(新:真 `TaskLedger` 喂合成事件——完成勾、失败与停止标、手动勾跳过、删除跳过、放回补收尾、重派替换、重放幂等、对话那声) | ~250 |
| `Tests/VelaTests/MainAgentToolsTests.swift`(增:`todo_id` 关联两笔、事件体字段、句式兜底、二派回绝、编号不存在) | ~120 |
| `Tests/VelaTests/AppMenuTests.swift`(增:待办面板菜单项、热键名不与既有冲突) | ~60 |

## 真机反馈后改的(2026-12-31)

用户上机后提两件,第一件当天改完(分支 `feature/todo-panel-entry`),第二件另立决策记录。

1. **关了面板,菜单上的勾还留着。** 根因:`TodoPanelWindow` 重写了 `close()`,想在程序关之前摘掉「用户关了」的回调;可用户点外框的关闭键(`performClose`)走的也是 `close()`,回调先被摘掉,`windowWillClose` 再叫时已经是空的,开关就没记成关。原先的测试走的是测试口 `closeByUser()`(假面板直接叫回调),把这条路盖住了。改法:去掉 `close()` 的重写,只有 `windowWillClose` 报「关了」;程序关由控制器先摘回调(`closeWindow()`),与任务面板 `closingInternally` 同一个意思。用户关了之后控制器放下这扇窗,再开是一扇新窗。补一条真窗口的行为测试:真的点关闭键,断言开关与存下来的值都成了关。
2. **要有快捷键打开。** 热键一直有,但按第 3 条「不设默认组合」,得先去设置里录才生效,用户不知道也就按不出来。改成默认 ⌃⌥T:
   - 走库的 `initial:`(只在没存过时写一次),用户在设置里清掉就不会回来——这是它比「运行时补默认」(指点工具键那套 `ensureDefault`)好的地方:那套「清掉 = 恢复默认」,一个常驻的全局热键关不掉。
   - 撞上用户早就录好的键(升级前对话窗口键恰好录成 ⌃⌥T、某个主热键或亲手录的工具键是它)时默认让路、清掉,要用户自己录;录制控件本来就拒绝与别的键重复,所以只会出现在升级那一次。补一条行为测试。
   - 这与 ADR-0012「主热键不设初始组合,免得抢走别的软件的键」有意不同:用户明确要「有快捷键打开」;⌃⌥T 不带 ⌘(⌘⌥T 在不少应用里是工具栏开关),撞了会让路,设置里改得掉。
   - 没选 WorkPanel 的 ⌘⌥K:带 ⌘ 的组合在别的应用里用得更多,全局热键会把它截走。
3. **有待办时,对话窗口输入卡片上方出一粒胶囊。** `TodoCapsuleOffer`(可观察对象,与「回到最新」的 `LatestOffer` 同一个理由:条数变了只有这一粒重画)+ `TodoCapsuleLayer`(左缘对齐输入卡片、顶边上方 {spacing.sm};审批卡或问卡盖着、上面放不下时不出);写「3 条待办」,点一下 `TodoPanelController.show()`(关着就开,开着就再摆到前面)。条数走账的写盘广播(`TodoBook.openCount`),不另存。界面说明在 `docs/design/chat-window.md`「输入卡片」。

本节的界面改动没写测试(样式与摆位);上屏由用户上机核。

## 起过的名字(待用户过目)

界面:待办面板、今天 / 全部 / 已完成(第一步已定)、交给 Vela、没办成(0052 已定)、撤销条。代码:`TodoPanelWindow` / `TodoPanelController` / `TodoPanelSettings` / `TodoPanelMenu` / `TodoQuery` / `TodoHandoffCoordinator` / 热键名 `velaTodoPanel` / 字段 `handoff`(任务号、派出时刻、结局)/ 参数 `todo_id` / 事件体字段 `todo` / autosave 名 `VelaTodoPanel`。用户回一句就改。2026-12-31 加:对话窗口的待办胶囊 `TodoCapsuleOffer` / `TodoCapsuleLayer`、`TodoPanelController.show()`、默认组合 `TodoPanelHotkey.defaultShortcut`;胶囊上写「3 条待办」。
