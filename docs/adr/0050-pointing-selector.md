# 选择器:按辅助功能节点挑元素,滚轮换层级,到顶是应用

2026-12-29。方向是用户定的;本篇是动手前的方案(调研完、对照过 DSH 与 Loupe),落地记录随后补在末尾。

## 背景

用户 2026-12-29 第三轮真机反馈之后说:「我觉得可以加一个选择器, 学习 /Users/gaozimeng/Learn/tools/Loupe, 可以用 ax 选择节点, 就不会有线选的问题了吧, 线选是不是就应该用图片啊, 还可以选择 app 级别」。

现有的两件「指元素」的办法都不牢靠:

- **图钉**:点一下 → 系统在这一点取最深的节点 → 按写死的规则往上爬(最多两级找控件、最多六级找输入框;窗口与应用一律丢掉)→ 钉成 ref。点之前看不到会钉到谁,爬到哪一级也改不了。
- **圈选**:在环里取最多 9 个点投票猜「胜出的那一个元素」,猜不准就说没认出(ADR-0019 决策 4)。按用户这句话改成只取图(ADR-0049 第三轮)。

用户要的是像 Loupe 那样:鼠标移到哪就高亮到哪、告诉你它是什么,点一下就是它;元素交给按辅助功能节点挑的选择器,圈选只管图;还能指到应用这一级。

## Loupe 怎么做(`/Users/gaozimeng/Learn/tools/Loupe`,MIT)

- **元素选择 = 悬停实时高亮 + 点击确认**(`Views/OverlayWindowController.swift:93、1449、2021`)。鼠标移动靠它自己覆盖窗上的 `NSTrackingArea(.mouseMoved)`(`:2442-2492`),读节点走系统的 `AXUIElementCopyElementAtPosition`(`Services/AXReader.swift:132-136`),不自己遍历、没有缓存、悬停每次重读。
- **节流**:悬停点存起来一次只挂一个读任务,新的移动覆盖旧的(`:1188-1200`);读在后台队列(`AXWork`),每次读带截止时间,等 200ms 还没回就判那个应用没响应(`AXReader.swift:48`)。
- **高亮**:一层只盖目标窗口的透明窗(`:291-304`),SwiftUI `Canvas` 画圆角描边 + 淡填充(`:2173-2201`);标签是元素上方的一个小窗,写角色与可见文字(`Button "Save"`),第二行一句提示,不是面包屑(`Views/ElementLabelView.swift:163-341`)。
- **app 级别是「范围」不是「标注」**:先选定要检查的那个应用(图标清单或 ⌃⌘L 选前台应用,`Views/AppIconPicker.swift`、`Services/AppCoordinator.swift:223-241`),标注一律挂在元素上;记的是 pid + 名字 + bundle id(`Models/AXElementInfo.swift:336-391`),重启后靠 bundle id 认回。
- **没有沿节点树换层级的功能**(全源码无方向键 / 滚轮换层级);框选收的是框内全部元素而不是图(`Models/BoxSelection.swift`、`Services/WindowScan.swift`)。
- 给 Agent 的是只读 MCP:按元素指纹(角色、标识、名字、角色链)现场重找并返回实时元素(`Services/NoteLocator.swift`、`Services/AgentLink/AgentLinkTools.swift:273-349`)。

## DSH 怎么做

- **没有用户侧的目标指定**:电脑操作子系统里所有用户交互都是授权与提示(`packages/computer-use/cua/src/access.ts`、`system-input.ts`),没有让用户圈选、指点、高亮确认的通道。
- Agent 侧只有「读整棵界面树的文本」:`getAccessibilityTree`(`packages/computer-use/cua/src/types.ts:221`、`api.ts:129-144`),元素编号是一份快照内的行号,重读就失效(`STALE_SNAPSHOT`,`cua-macos/native/Sources/CuaNative/AXAccess.swift:201-204`);没有「某点取元素」的模型接口。
- 它内部悬停取元素用的也是 `AXUIElementCopyElementAtPosition`(`AXAccess.swift:163-183`)——与 Vela 图钉同一招。
- 应用级别用应用句柄:按 bundle id 或 pid 定位(`CuaApp`,`types.ts:371-395`;`getApp / findApps`,`:397-427`),可以读应用级的树;没有「按指点的应用收窄搜索」这种参数。
- 没有按指纹重找元素的逻辑(`packages/computer-use/` 下 fingerprint 只用于代码签名)。

## Vela 现在(2026-12-29 核过)

- `AXSnapshotter.resolvePoint`(`Sources/ScreenContext/AXSnapshotter.swift:355-361`)→ `probe`(`:378-386`):窗口清单找盖住这一点的他应用窗口的 pid → `AXUIElementCopyElementAtPosition` 取最深节点 → `PointResolver.control` 爬级(`Sources/ScreenContext/PointResolver.swift:106-131`)→ `pin`(`:389-407`,**只收 hit-test 的结果**)。
- 机制上 ref 表对任意节点都能钉:`RefAllocator.pin` 对任意 `AXUIElement`(`Sources/ScreenContext/AXSnapshot.swift:156-165`)、`PinnedEntry` / `AXElementHandle` 对任意元素都能构造;取父节点有 `LivePointReader.parent`(`PointResolver.swift:268-272`)、应用根有 `AXUIElementCreateApplication(pid)`。「只能钉 hit-test 结果」是入口形状的限制,不是机制限制。
- 没有界面树的内存缓存(`ScreenSensor` 每轮重采),所以悬停时「指针下是什么」每次都得走 AX。
- 覆盖窗视图只处理按下 / 拖动 / 抬起(`Sources/Vela/Pointing/PointingOverlayView.swift:60-93`),跟踪区没开 `.mouseMoved`(`:255-262`);滚轮有先例(`Sources/Vela/ImageViewer/ImageViewerEventView.swift:77`)。
- Agent 侧:`click(ref:)` 按 ref 查表(`Sources/CommonTools/ClickTool.swift:66`),ref 的属主应用决定后续动作的落点(`ActionTarget.resolve(for:)`,`Sources/ScreenContext/ActionTarget.swift:74-79`);`open_app(name:)` 成功后改写任务目标,是现有唯一的「切应用」杠杆(`Sources/CommonTools/OpenAppTool.swift:94-113`);`find_control` 没有限定应用的参数。

## 决定

1. **「选择器」替换图钉**(用户 2026-12-29:「我觉得图钉没用啊」——原方案是加成第四件、图钉留着,被这句话推翻)。工具变成三件:选择器(工具键 1)、圈选(2)、截图(3)。装填后鼠标移到哪,覆盖窗高亮到哪,旁边写出它是什么;点一下 = 钉住高亮的那个节点。图钉的取节点链路(系统 hit-test 取最深节点 → 爬级规则)原样变成选择器的默认层级,只是多了一圈高亮、多了换层级。老的「图钉」指向在已有记录里还要能读出来(枚举里留作旧值,界面上不再出现)。
2. **层级**:
   - 默认层级 = 图钉现在的爬级结果(点一下钉到的节点与图钉相同,行为不变)。
   - **滚轮向上**一级级放宽到父节点,再往上是窗口,到顶是应用;**向下**收窄。指针移到别的元素上回到默认层级。
   - 触控板的滚动有惯性:按累计位移分级(每 40 点一级),惯性阶段不计,免得一甩冲到顶。
   - 应用级 = 一路放到顶,钉的是应用根节点。
3. **高亮与标签**(画在覆盖窗上,AppKit,与记号同一套墨色):节点外框圆角描边 + 淡填充;标签复用记号胶囊的画法——第一行角色「标题」,第二行最多三级的面包屑(从外到内)+ 一句提示「滚轮 换层级」。应用级的标签写「应用「Safari」」,高亮落在指针所在的那扇窗口上。
4. **取节点**:照 Loupe 的节流——一次只挂一个读任务、新的移动覆盖旧的;在后台线程走系统 hit-test 取最深节点,再沿父链读到应用根,每级读角色、标题、位置大小;沿用 250ms 预算,超时这一次不高亮、不报错。
5. **钉住任意层级**:`AXSnapshotter` 加公开入口「钉这个元素、按批号」(把只收 hit-test 结果的 `pin` 放宽)。
6. **应用级的指向给 Agent**:`PointedElement(role: "AXApplication", label: 应用名)`,「用户指了」里写 `- 应用「Safari」(选择器)`;主 Agent 与干活 Agent 的提示词各加一条:应用级的指向 = 用户要你在这个应用里干活,先 `open_app` 切到它再找。`click(ref:)` 碰到应用级的 ref 明确报「这是应用级的指向,不能点;用 open_app」,不再退到点屏幕中央。
7. **两路一样**:按住说话(工具键 1 或小条上的按钮)与对话窗口(胶囊上第一粒)都能用;悬停高亮、滚轮换层级、点击钉住不依赖键盘焦点。
8. **图钉的枚举值留着只为读旧记录**:界面上、工具键里、`allCases` 驱动的按钮清单里都没有它了;已有的会话记录里「(图钉)」那几行还要能原样读出来。

## 照搬哪些、哪里有意不同

- **照搬 Loupe**:悬停高亮 + 点击确认;一次一个读任务的节流;后台读、带截止时间;标签写角色与可见文字;「不靠缓存、每次 hit-test」的取舍(Vela 本来就没有树缓存)。
- **有意不同**:
  - Loupe 先限定一个应用、覆盖窗只盖那个应用的窗口;Vela 的覆盖窗盖所有屏,按窗口清单找到指针所在的应用再取节点(图钉现在就这么做)。
  - Vela 加滚轮换层级与应用级指向(Loupe 没有)。
  - Loupe 的标签是独立小窗;Vela 画在覆盖窗上(与记号同一张方子,少一类窗口)。
  - Loupe 的框选收元素;Vela 的圈选按用户的话只取图。
- **比 DSH 多的**:用户侧的目标指定本身;ref 按批存活而不是按快照。**比 DSH 少的**:整棵树的文本视图(Agent 侧已有 `find_control` / `look`,这次不动)。
- **系统自带或别家**:macOS 自带的「辅助功能检查器」能沿树上下走但面向开发者、常驻窗口、不能把结果交给 Agent;Xcode 的视图调试器只管自家应用。都不如做进指点里。

## 用户定的

- **选择器替换图钉,图钉拿掉**(「我觉得图钉没用啊」)。

## 替用户定的(他还没过目)

- 滚轮换层级(Loupe 没有这功能;键盘方向键要再注册全局键,滚轮不用)。
- 不滚轮时点一下,钉到的和原图钉是同一个节点(默认层级沿用图钉的爬级规则)。
- 应用级 = 树根,高亮落在指针所在窗口。
- 标签带面包屑(Loupe 只写角色与文字)。
- 工具键编号不动位:选择器占原来图钉的 1,圈选 2、截图 3 不变;用户给图钉录过的工具键归选择器用。
- 名字:「选择器」(用户原话);读屏与悬停提示「选择器:移到哪高亮到哪,点一下选中;滚轮换层级,到顶是整个应用」。

## 没做的

- 菜单里的项钉不了(菜单在覆盖窗之上;Loupe 用空格键 + 把覆盖窗提到菜单之上解决)。
- 一次框住多个元素(Loupe 的框选)。
- ref 失效后按「父链 + 角色 + 标题」重找(Loupe 的指纹匹配;`ElementFingerprint.swift:69-84` 的打分可借鉴)。
- 悬停到别的应用的浮动面板上时不高亮(图钉现在也取不到:窗口清单只认普通层级的窗口)。

## 验收

① 装填选择器后移动鼠标,高亮跟着走,标签写对角色与标题;② 滚轮向上高亮逐级变大(父节点 → 窗口 → 应用),向下变回;③ 点一下钉的是高亮的那个节点,不滚轮时与原图钉钉的是同一个;④ 应用级的指向发出后,Agent 先切到那个应用再干活;⑤ 界面上没有图钉了,老记录里的图钉指向还能读出来;⑥ 两路一样。前五条有测试,上屏的观感要用户真机看。

## 估算

产品代码约 500 行(取节点链与钉住入口约 100、悬停与滚轮的状态机约 120、覆盖窗高亮与标签约 150、工具枚举与消息渲染约 80、提示词与 `click` 守卫约 30),测试约 250 行。

## 落地记录(2026-12-29)

由 ZCode 按本篇实施,产品代码约 560 行、测试约 210 行,与估算相近。八条决定的落点:

1. **选择器替换图钉**:`PointingTool.selector`(rawValue「选择器」)入枚举,`selectable` = 选择器、圈选、截图,`keyed` 只在 `selectable` 里找(工具键 1 归选择器);`PointingToolKey.pin` 改名 `selector`,热键存储名仍是 `velaPointingPin`(用户录过的组合原样归选择器);`PointingTool.pinsElement` = pin 或 selector(控制器开代号、渲染都认它)。界面上出现「图钉」的只剩旧记录的解码。
2. **层级**:取链与默认层级在 `PointResolver.chain`(泛型于 `PointTreeReading`,假树可测;`defaultIndex` = `control(from:)` 在链上的下标,行为不变);滚轮换层级在 `PointingHovering.level`(触控板按累计位移每 40 点一级、滚轮行单位一格一级、夹在链内且夹住后余量作废)+ `PointingOverlayView.scrollWheel`(`momentumPhase != .none` 不计);指针挪到别的元素回默认层级(链变了才重置,同一元素上滚轮换过的层级保持)。
3. **高亮与标签**:画在覆盖窗内容视图上(`PointingOverlayView.drawHover`/`drawHoverCard`),墨色是 `InkAlpha` 新增的 `hoverOutline`/`hoverFill`,卡复用记号胶囊的底与边;卡三行 = 角色「标题」、从外到内最多三级的面包屑(「›」连,写角色)、「滚轮 换层级」;放高亮框上方居中、放不下放下方(`PointingHovering.cardRect`)。应用级的高亮落在指针所在的那扇窗口上(链里带了 `windowFrame`)。
4. **取节点**:`AXSnapshotter.probeChain`(公开、250ms 预算、超时回 nil;命中窗口/应用本体即原爬级选不出 → 整链 nil,与图钉同口径);节流照 Loupe 在 `PointingHovering` 的视图扩展里——一次只挂一个读任务、读期间的移动只记最新点、回来接着读;读在 `Task.detached` 后台线程。
5. **钉任意层级**:`AXSnapshotter.pinChainLevel(at:level:generation:)` 按点击那一刻现读的链钉 `level` 那级;私有 `pin` 放宽成 `pin(element:pid:role:label:appName:generation:)`(internal,测试可打),批号守卫照旧。
6. **应用级的指向**:`PointedElement(role: "AXApplication", label: 应用名)`;`PointingMessage.render` 三种行(`- [eN] 角色「标题」(选择器)` / `- 应用「名」(选择器)` / `- 窗口「标题」(选择器)`,应用与窗口行不带 [eN]);主 Agent 与干活 Agent 的提示词各补一句「先 open_app 切到它再找」;`click(ref:)` 碰到应用级 ref 直接 rejected「用 open_app」,不退坐标点击。
7. **两路一样**:悬停与滚轮都长在覆盖窗的内容视图上(每块屏一层同一套),读链口由组装根注入(`AppEnvironment` 把 `snapshotter.probeChain` 交给 `PointingSurface.hoverProbe`,再转每层视图);不依赖键盘焦点。
8. **枚举旧值**:`PointingTool.pin`(rawValue「图钉」)与手势 `.pin(CGPoint)` 留着能解码旧记录;渲染、按钮清单、工具键里都不再出现。

验收对应(①–⑥ 的测试,全部可自动化):① `PointingHoveringTests/cardLines`(角色「标题」与面包屑)+ `hoverThrottlesAndResets`(高亮链与层级跟着读链走);② `PointingHoveringTests/wheelLevels` + `hoverThrottlesAndResets`(滚到应用级、换元素回默认);③ `PointingControllerTests/selectorPinsPointAndLevel`(钉「点 + 层级」)+ `PointingTests/chainWalksToAppRoot`(默认层级 = 原爬级会选的那级);④ `PromptSemanticsTests/appLevelPointingGuidance` + `ActionEffectToolTests/appRefRefused`;⑤ `PointingHoveringTests/visibleTools` + `PointingMessageTests/selectorUnresolvedAndLegacyPinDecode`;⑥ 悬停长在覆盖窗视图上,两路共用(覆盖窗既有行为测试照旧绿)。上屏观感(高亮粗细、卡的密度、手型指针)要用户真机看,没验。

落地时替用户定与没做的(在「没做的」一节之外):

- 点击钉的是**点击那一刻现读**的链上 `level` 那级(不是悬停缓存的那条链):悬停与点击之间界面变了的话,钉的是当下同层级的节点——Loupe 也是现场重找的思路;代价是极端情况下(同一位置元素换了)钉到的与最后高亮的不是同一个,概率与后果都小。
- 选择器的光标用系统手型(`pointingHand`),不做自绘(图钉那套自绘指针留着没删,旧枚举值仍会走到)。
- 选择器图标 `cursorarrow.click.2` 没有实心款,装填态靠底色 fillActive 区分(与截图的圆款实心不同,工具栏不变宽)。
- 窗口级标题在取链时对 `AXWindow` 特例读 `AXTitle`(点 `PointNodeInfo.labelAttributes` 对容器角色不读标题的隐私规则放行,只这一级、只标题):「窗口「标题」」的行要它。
- 「读期间取消更早的在飞读」没做(在飞的照旧落,不适用就丢弃):节流要的是「别堆任务」,取消省不下多少,反添状态机。
- 悬停期间指针进菜单栏 / 浮动面板:窗口清单只认普通层级,链读不到 → 不高亮,与图钉同口径(「没做的」第 4 条)。

### 第二轮评审收口(2026-12-30)

- **父链硬上限 32 级**(`PointResolver.maxChainDepth`):父链成环的畸形树到顶整链作废,不在 250ms 预算里空转几百次 IPC。这是有意取舍:网页深嵌套超过 32 级父链时整条链按读不到兜底(不滚轮就没有高亮),换确定性预算。
- **覆盖窗打开 `acceptsMouseMovedEvents`**:`makeWindow` 显式设真——NSWindow 默认不分发 mouseMoved,跟踪区开着 `.mouseMoved` 也收不到,悬停会是摆设(Loupe 同一处显式打开)。没装填时窗口本就 `ignoresMouseEvents`,不会因此多收事件;真窗属性有测试盯住。
- **人读口径统一成一句**(`AXSnapshot.Element.displayText`:应用级「应用「名」」、窗口级「窗口「标题」」、其余 shortRole「标签」):悬停卡、屏上记号胶囊、钉住的 summary(click / type_text 回执与远端 proto 显示)、屏幕观察元素表行(钉住的元素每次快照都并进表,`ScreenSensor.line`)、「用户指了」应用/窗口级行(手写同形)——五处同一句,应用级不再落成 `other「Safari」`、窗口级不再落成 `window「起始页」`。
- 记号胶囊改为**先截标签(24 字)再包引号**,收尾的「」不丢(上一版截整串会停在半截)。
- 悬停卡面包屑中英混排(上一版有意不改,词表是给模型的封闭词表):**2026-12-30 已做(084388e8)**——面包屑各级改写给人读的中文角色名(`AXSnapshot.Element.chineseRole`,归一与 `shortRole` 同一泉源:输入框统一「输入框」、词表外「其他」,应用级「应用」),如「应用 › 窗口 › 按钮」;第一行标题与给模型的元素行(`[eN] button「登录」`)照旧英文,`shortRole` 本身不动。
