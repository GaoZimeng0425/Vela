# 待办面板的看板:大面板、自己定的列、拖拽换列

2026-12-31。用户原话(当天真机反馈):「为什么待办没有学习 workpanel 那样,是大面板+多个 column 的方式,为什么只有 TODO?」参考 `/Users/gaozimeng/Learn/mine/WorkPanel`(看板透镜 `WorkPanel/UI/Board/KanbanLensView.swift`、列 `WorkPanel/Models/BoardColumn.swift`、面板 `WorkPanel/UI/Panels/BoardPanelController.swift`、拖拽 `WorkPanel/UI/DesignSystem/ReorderableDrop.swift` 与 `DeferredDrop.swift`)。面板不在 agent harness 领域,不对照 DSH;工具那一头对照过。

## 背景

需求表「待办面板」那一块的「看法」一行(`docs/roadmap.md` 第 3 节)把「自己加列、拖拽换列」放进了「以后」那一列,第一版(ADR-0056)只做了三种看法的单列清单,面板 380×520。这是我当初划的范围,不是技术限制:待办条目没有「在哪一步」的字段,列要动账的格式。用户上机后要 WorkPanel 那样的大面板 + 多列。

## WorkPanel 怎么做

- 面板贴屏底、宽 80%(最小 760)、高 ≥360,顶上一条把手拉伸;能成为 key 窗(Esc 收起)。
- 看板透镜:用户自定义的列 + 最后一列虚拟的「归档」;列等宽(最小 260,放不下横向滚);列头是名字、条数、「+」、「⋯」(排序、重命名、删除——至少留一列);末尾一粒「加列」,弹系统的 alert 填名字。默认列「计划中 / 开发中 / 测试中」。
- 拖拽:落点挂在**列容器**上(`reorderContainer` / `deferredDrop`)——嵌在 ScrollView 里每张卡各自的 `dropDestination` 在 macOS 上不可靠,会穿透到外层、永远追加到末尾;松手后 0.35 秒再落库,盖过系统拖拽影像淡出的那段。拖进归档 = 完成,拖出归档 = 重开。

## DSH 怎么做(工具那一头)

`packages/todo/tool-todo/src/index.ts` 的 `todo_write`:整份替换,条目只有 `content` 与 `status`(`pending` / `in_progress` / `completed`,至多一条 `in_progress`),每轮开头清空;没有列、不跨会话。

## Vela 现在怎么做(本篇之前)

ADR-0056:面板 380×520、三种看法(今天 / 全部 / 已完成)的单列清单,不成为键盘焦点;条目字段见 ADR-0052(编号、标题、备注、优先级、到期、做完的时刻、「今天做」、交接);工具 `todo_add` / `todo_list` / `todo_update` / `todo_remove`,记改删只认用户亲自说的话。

## 决定(2026-12-31)

1. **账加「列」**(`Sources/Vela/Todo/TodoStore.swift`):`TodoBook.columns: [TodoColumn]`(`id` 是 UUID 字串、`name`;顺序就是数组顺序),`TodoItem.columnID: String?`。`version` 升到 2。读旧文件(v1,没有这两个键)时补默认两列,条目的列按「没填」处理;旧版 Vela 读新文件会忽略多出来的两个键。列的加减改名是 `TodoBook` 上的纯函数(加、改名、删),面板与工具共用。
2. **默认两列「收件箱」「进行中」**(名字待用户过目),外加最后一列虚拟的「已完成」(就是 `completedAt != nil`,不另存)。「已完成」是保留名,用户定的列不能叫它。条目的列没填、或指到已删的列,算在第一列;至少留一列。
3. **面板放大**:默认 760×480、最小 520×320。位置的自动保存名换成 `VelaTodoBoard`——旧的保存值是 380 宽的小窗,带过来一开就是挤着的看板;位置因此重置一次。
4. **四种看法**:「看板」排最前、是默认(原来默认「今天」);关掉再开回「看板」。其余三种仍是清单,过滤与排序照旧走 `TodoQuery`。面板自己的看法枚举 `TodoPanelLens` 与工具用的 `TodoQuery.View` 分开,工具那边不添看法。
5. **看板的样子**(`Sources/Vela/TodoPanel/TodoBoardView.swift`):列等宽(最小 220,放不下横向滚);列是玻璃上的填充层({colors.fill}、{rounded.lg}),卡片是 {colors.fill-hover},卡片内容沿用清单那一行(圆圈、标题——这里放到两行、优先级与「今天做」的小标、到期、交接状态、「⋯」菜单)。列头:名字、条数、「⋯」(改名…、删掉这一列);末尾一粒「加一列」。「已完成」列只列最近 30 条(按完成时刻倒序),多出的写一句「还有 N 条」。
6. **拖拽**:照 WorkPanel 的两条——落点挂在列容器上、松手后 0.35 秒再落库。拖进「已完成」= 勾掉(写 `completedAt`),从「已完成」拖回一列 = 重开并换列;列内不手动排序(仍按过期的在前、到期早的在前)。不做列的排序规则。
7. **加列、改名走对话**:面板不成为键盘焦点(ADR-0056 第 2 条),打不了字。「加一列」与「改名…」点一下,对话窗口打开、输入框里填进一句引子(「给待办面板加一列:」「把待办面板的「收件箱」改名为:」),用户补上名字说出去,由工具落账。删列走列头菜单:里面的待办挪到第一列;只剩一列时那一项灰。
8. **工具**(`Sources/Vela/Todo/TodoTools.swift`):新加 `todo_columns`(`action`:add / rename / remove;按列名找列),记改删只认用户亲自说的话,与另外四个一样;只读规划档也照给。`todo_add` 与 `todo_update` 各加可选的 `column`(列名;不填进第一列;没有这一列回绝,并报现有哪几列)。`todo_list` 的行里带上列名。删到只剩一列回绝。
9. **系统提示词**(`MainAgentPrompt`):开头那份里待办的一句加上 `todo_columns`,「要办的事用待办」那条补一句列怎么改。开头那份因此动一次,前缀缓存一次性失效(ADR-0026 第 22 节)。
10. **没做的**:列内手动排序、列的排序规则与拖动排序;列的颜色;象限、复盘、甘特透镜(仍在需求表「以后」里);手机端;面板里直接打字。另有评审点出、没并进去的两条:工具里没改成也写一次盘(`todo_columns` 加列重名之类,面板拖回原列那条已经不写了);比当前版本号更高的账没有防线——照读、下次写盘降回 v2、不认识的键丢掉(旧代码也从不看 `version`)。**降级**(换回旧版 Vela)读新文件没问题,但写回时列与条目所在的列会整体丢掉。

## 评审(2026-12-31,一轮)

一个评审代理只读看了全部改动:**没有必须修**;六条建议,当场并进去四条——「已完成」留作保留列名;拖拽的载荷带 `todo:` 前缀,别的应用拖来的纯数字不算;拖回原列、做完的再拖进「已完成」不白写一次盘;`todo_update` 先过「用户亲口说」再解析列名(与 `todo_add`、`todo_columns` 同一口径)。另两条记在上面第 10 条,降级那一句也补在第 10 条。它核过 WorkPanel 与 DSH 的事实都对着原文;没编译、没跑测试(那是我这边做的)。

## 照搬哪些、哪里有意不同

- 照搬 WorkPanel:自己定的列 + 虚拟的完成列、列容器级的落点与延迟落库、列头的「⋯」(改名 / 删)、末尾加列、等宽列放不下横向滚。
- 有意不同(对 WorkPanel):
  - **不贴屏底、不做拉伸把手**:Vela 的面板是自由窗、位置自动保存(与任务面板同一套);用户要的是「大」和「多列」,不是停靠。
  - **加列 / 改名走对话引子,不弹 alert**:alert 要成为 key 的窗,与面板不夺焦的规矩冲突;Vela 本来就是说话办事的。
  - **不做列内排序**:Vela 的清单按到期排、过期的在前,是「今天该做什么」的口径;WorkPanel 是手动拖序。
  - **默认列是「收件箱 / 进行中」**,不是「计划中 / 开发中 / 测试中」:Vela 的待办是用户自己的事,不是软件开发流程。
  - **完成列叫「已完成」**不叫「归档」:与已有的看法、`todo_list` 的 `view` 同一个词。
- 照搬 DSH:默认两列加完成列,正好是它 `pending / in_progress / completed` 的三个状态。
- 有意不同(对 DSH):列由用户定、可加可改名,不锁死三个;待办跨会话持久(它每轮清空);「完成」不是状态字串,仍是 `completedAt`。
- 更简单的现成做法:不另做一份看板数据,列只是账里多一张小表;卡片直接复用清单那一行的视图。

## 没验的与已知风险

- 拖拽在不成 key 的面板里能不能起来,代码上按 AppKit 的规矩应当能(拖拽会话不要 key 窗),**没在真机上核过**;上机第一件就看它。
- 面板是测试进程里拉不起来的(ADR-0056 验收 ⑪),看板的摆位、拖拽、引子进输入框都没写测试,只有账与工具那一头有。

## 验收

① 旧的 `todos.json` 升级后照读:条目都在第一列,补上「收件箱」「进行中」两列;② 拖卡换列落账、重启照旧;拖进「已完成」勾掉、拖回重开;③ 点「加一列」→ 对话窗口打开、输入框里有引子,补上名字说出去后列出现;「改名…」同理;删列后里面的待办在第一列,只剩一列时删不掉;④ 对话里「给待办面板加一列叫等待」「把买牛奶挪到进行中」都成,没有这列时回绝并报有哪几列;⑤ 面板默认 760×480,其余三种看法照旧。

## 估算(按文件)

产品代码约 480 行:

| 文件 | 行数 |
|---|---|
| `Sources/Vela/Todo/TodoStore.swift`(改:`TodoColumn`、`columnID`、自定义解码与迁移、列的加减改名) | +70 |
| `Sources/Vela/Todo/TodoTools.swift`(改:`todo_columns`、两个 `column` 参数、行里带列名) | +110 |
| `Sources/Session/MainAgentPrompt.swift`(改:两处一句话) | +4 |
| `Sources/Vela/TodoPanel/TodoBoardView.swift`(新:看板、列、卡片、落点) | ~200 |
| `Sources/Vela/TodoPanel/TodoPanelViews.swift`(改:看法枚举、四段选择器、行的标题行数) | +30 |
| `Sources/Vela/TodoPanel/TodoPanelController.swift`(改:看板的列、拖到哪一列、引子、默认大小与自动保存名) | +45 |
| `Sources/Vela/Chat/ChatWindowController.swift`(改:`prefill`) | +10 |
| 接线:`AppEnvironment` | +2 |

测试约 150 行:

| 文件 | 行数 |
|---|---|
| `Tests/VelaTests/TodoStoreTests.swift`(增:旧账迁移、列的加减改名) | +60 |
| `Tests/VelaTests/TodoToolsTests.swift`(增:`todo_columns` 三种、`column` 参数、回绝) | +60 |
| `Tests/VelaTests/TodoPanelControllerTests.swift`(增:拖进「已完成」勾掉、拖回重开、删列挪条目) | +35 |

## 起过的名字(待用户过目)

界面:收件箱、进行中、已完成、看板、加一列、删掉这一列、还有 N 条。对话里的引子:「给待办面板加一列:」「把待办面板的「X」改名为:」。工具:`todo_columns`,参数 `action` / `column` / `name`;`todo_add` 与 `todo_update` 的 `column`。代码:`TodoColumn`、`columnID`、`TodoPanelLens`、`TodoBoardView` / `TodoBoardColumn` / `TodoBoardCard`、`prefill`;自动保存名 `VelaTodoBoard`。
