# 选择器补三件:钉菜单项、拖框多选、ref 失效按特征重找

2026-12-30 立。ADR-0050 落地时有意留到以后的三件(该篇「没做的」前三条),本篇动手前把它们定下来;参照物都是 Loupe(`/Users/gaozimeng/Learn/tools/Loupe`,MIT)。

## 背景

选择器(ADR-0050,develop `06124798` 合并)替换了图钉:装填后鼠标移到哪就高亮哪个辅助功能节点、点一下钉住,滚轮换层级,到顶是整个应用。用户 2026-12-30 点名要把当时留下的三件补上:

1. **菜单里的项钉不了**:菜单窗口在覆盖窗之上,悬停与点击都到不了覆盖窗。用户原话参照的 Loupe 是「空格键 + 把覆盖窗提到菜单之上」解决的。
2. **一次框住多个元素**(Loupe 有框选):现在只能一个个点。
3. **ref 失效后按特征重找**(Loupe 有指纹匹配):钉住的元素在界面变了之后找不到了,现在只能报失效。

方向上用户已定:两路一样(按住说话的小条与对话窗口的胶囊),不依赖键盘焦点。

## Loupe 怎么做(2026-12-30 核过)

- **菜单**(`Views/OverlayWindowController.swift`)。它现在的做法比 ADR-0050 调研时记的「空格键 + 提层级」更细:
  - 每 1/15 秒查一次窗口清单,看被检查的应用有没有开着菜单(`startSurfaceTracking` `:1862-1868`、`checkMenuSurface` `:1871-1893`;`Models/MenuBarApps.swift` 的 `MenuSurfaceFinder` `:75-107`——菜单不是 AX 的窗口,但是窗口服务的窗口:主菜单栏层 24、状态栏 25、弹出菜单 101,它认 20..<200 这一段,200 以上的 tooltip 不算)。
  - 有菜单开着就把覆盖窗自动提到「菜单层再高一级」(`menuModeDidChange` `:1905-1907`:`max(菜单层, floating) + 1`),高亮就能画在菜单上;菜单收起自动落回 `.floating`。
  - 但菜单开着时覆盖窗反而**放行点击**(`applyMouseHandling` `:1824`:`menuSurface != nil` 时 `ignoresMouseEvents = true`),菜单照常能用——空格才钉(`menuNoteKey` `:253`、`:316`),因为「一点就会选中那一项」(`:1809-1810` 的注释)。空格这个全局热键只在「指针悬在菜单上」的片刻注册(`:1825`、`:535-536`),别处打字不受影响。
  - 空格用的是 Carbon `RegisterEventHotKey`,类注释写明:「热键在任何应用在前台时都到得了 Loupe,**别的应用的菜单开着时也到得了**,那个应用看不到这次按键」(`Services/GlobalHotKey.swift:11-13`)——这是「菜单开着时全局热键照发」的实证。
- **框选**(`Models/BoxSelection.swift`、`Services/WindowScan.swift`)。拖框期间对**指针所在窗口做一次树遍历**:从按下点 hit-test 起沿父链爬到 AXWindow(`WindowScan.window(at:)` `:244-253`),DFS 收「一整件」的元素(按钮、文字、图片等,`BoxRules.onePiece` `:11-16`);框扫到哪读到哪(near/far 两个队列,`:121-151`),松手后等框内读齐、最多等 2 秒(`settle` `:52-67`);预算是 10 秒 / 12000 节点 / 深 60(`:12-14`)。框住什么按「触碰就算」判(交叠 ≥3 点或元素半宽,`BoxRules.touches` `:32-36`),整框被一个更大的元素包住时收那个更小的背景(`caught(by:)` `:124-146`),列表行整行横扫就收整行(`:134-145`),最后按阅读顺序排(`:146`)。
- **指纹重找**(`Models/ElementFingerprint.swift`、`Services/NoteLocator.swift`、`Services/AgentLink/AgentLinkTools.swift:273-349`)。
  - 指纹五件:角色、subrole、开发者标识(过滤掉系统生成的 `_NS:31` 与菜单动作名 `menuAction:`,`:96-117`)、名字(标题或描述)、文字标签的词,外加从应用到自己的父链角色(`:17-18`)。
  - 打分(`matchScore` `:69-84`):角色不同直接出局;标识相同 +100、标识不同非空出局;名字相同 +50;文字相同 +40;subrole 相同 +2;父链角色后缀相等 +10(`pathsMatch` `:88-93`)。**过线 40 分**(`confidentScore` `:21`)才认——即必须有标识、名字或文字层面的命中,不能只靠角色与位置。
  - 重找入口:先在「最后见到的位置」hit-test,连同往上最多三级祖先逐个打分(`ElementSearch.checkSpot` `NoteLocator.swift:314-334`);有标识可认的挪了位置的,再全窗口 BFS(最多 3000 节点、深 40,最高分优先、同分取离原位置近的,`searchWindowsForMatches` `:338-373`)。每约一秒查一次徽章下的元素,挪了就跟着(`NoteLocator.check` `:156-171`)。
  - 菜单角色不追(菜单是瞬态的,`isTrackable` `:142-149`)。
  - 给 Agent 的 `inspect_element`:按指纹现场重找,拿找到的位置再 hit-test 一次返回**实时**元素(`AgentLinkTools.swift:293-347`);找不到如实报失效,附最后一次见到的坐标让人传 x/y 再试(`:326-327`)。

## DSH 怎么做(补查结论)

失效之后没有自动重找:`STALE_SNAPSHOT` 一律是抛错并把「重读」写进错误消息(`cua-macos/native/Sources/CuaNative/AXWorker.swift:203`「Snapshot expired; read fresh getAccessibilityTree」、`:220`、`:632`,`packages/computer-use/cua/src/coordinates.ts:61`),恢复完全交给模型——系统提示词里写明「把 WINDOW_CHANGED、STALE_SNAPSHOT、SCREENSHOT_REQUIRED 当作必须先做那一次新观察再重试」(`packages/computer-use/cua/src/guidance.ts:77`)。元素编号按快照失效,重读后编号就换,没有任何「按特征把旧编号接回新元素」的逻辑。ADR-0050 已记前半,本篇补的正是这后半:**DSH 没有可搬的,指纹重找是比它多的**。

## Vela 现在(2026-12-30 核过)

- **菜单钉不了的原因**:悬停与点击都走「该点最上层窗口」的判定,而那个判定只认普通层(layer 0)的窗口——`LivePointHitTest.topmostForeignPID`(`Sources/ScreenContext/PointResolver.swift:253-271`)看到菜单栏、Dock、浮动面板一律回 nil(「不越过它去钉下面那个应用的元素」)。覆盖窗本体在 `.floating − 1`(`Sources/Vela/Pointing/PointingOverlay.swift:323`),菜单窗口(层 101)压在它上面:装填着时鼠标事件在菜单那一块到不了覆盖窗,悬停高亮熄灭、点击落到菜单上等于替用户选了菜单项。
- **框选**:选择器的手势只有「点 + 层级」(`PointingOverlay.gesture` `PointingOverlay.swift:351-363`,`.select(point:level:)`),按下拖走也按按下那一点算;拖动期间画的是笔迹不是矩形(矩形只有截图工具画,`PointingOverlayView.draw` `:177-179`)。没有一次多钉的路:一手势 → 一序号 → 一处(`PointingController.gestureDone` `Sources/Vela/Pointing/PointingController.swift:281-301`)。**一批最多几处:没有上限**——`PointingLoader`、`PointingMessage`、`PointingController` 里都没有处数上限(旧「9」是圈选取点投票的取样数,ADR-0049 起圈选只取图、`LassoSampling` 里已无此数);滚轮在按住期间照常参与(`scrollWheel` 只挡惯性,`PointingOverlayView.swift:116-119`)。
- **ref 失效**:三个会动屏幕的工具各有一行 ref 解析——click(`Sources/CommonTools/ClickTool.swift:66`)、scroll(`Sources/CommonTools/ScrollTool.swift:52`)、type_text(`Sources/CommonTools/TypeTextTool.swift:46`),查不到走 `staleRef`(「已失效(屏幕已变),请按最新屏幕观察里的编号重试」,`Sources/CommonTools/BuiltinTools.swift:41-43`);查到了但元素死了,click 在 `currentFrame()` 为 nil 时报「已不在屏幕上」(`ClickTool.swift:88`)。钉住的元素句柄跨快照保活在表里(`AXSnapshotter` 的 `pinnedTable` + `replaceTable` 合并,`Sources/ScreenContext/AXSnapshotter.swift:434-452`、`:489-503`),死的是 AX 句柄本身——没有按特征把它接回新元素的路。落点解析(`ActionTarget.resolve(for:)` `Sources/ScreenContext/ActionTarget.swift:85-90`)用同一张表取属主,死句柄的属主 pid 还在,不受影响。
- **打分**:仓库里没有现成的元素指纹打分。全局搜 `fingerprint` 只命中插件与钩子的清单指纹(`Sources/Plugins/PluginFingerprint.swift` 等);`find_control` 是按文字 contains 搜索(`SnapshotBuilder.search` `Sources/ScreenContext/AXSnapshot.swift:341-384`),不打分。**Loupe 的 `ElementFingerprint.swift` 是它的文件,不是 Vela 的**——ADR-0050 引的 `:69-84` 打分要新写。
- **热键中心支持「按住」**:工具键本来就是按下、松开各报一次(`KeyboardShortcuts.events(for:)` 交付 `.keyDown`/`.keyUp`,`Sources/HotkeyCenter/PointingToolKeys.swift:87-95`),「按住装填、松手卸」就是现有语义(`PointingLoader.held`)。库底下是 Carbon `RegisterEventHotKey`(checkout `KeyboardShortcuts/Sources/KeyboardShortcuts/HotKey.swift`),它另有一套「菜单模式」:那是为**自家**菜单开的(监听进程内的 `NSMenu.didBeginTrackingNotification` + `.eventTracking` 模式的本地监视器);别人应用的菜单开着时走的就是普通 Carbon 派发——Loupe 的空格实证这条路是通的。
- **窗口层级的先例**:仓库里改过 `.level` 的地方——覆盖窗与记号 x 小窗 `floating − 1`(`PointingOverlay.swift:323`、`PointingMarkerClose.swift:30`)、工具栏 `.floating`(`PointingToolbar.swift:151`)、对话窗钉住 `floating − 2`(`ChatWindowController.swift:327`,任务面板跟着切 `TaskPanelController.swift:210`)、设置窗跟随(`SettingsWindow.follow`)。**没有用过菜单级**(`popUpMenu` 全仓无命中),这次是第一次。
- **钉住机制对任意节点可用**:`AXSnapshotter.pin(element:pid:role:label:appName:generation:until:)`(internal,`AXSnapshotter.swift:434-452`)对任意 `AXUIElement` 都能钉,批号守卫照旧——菜单项、框选结果都不需要新的钉住机制,只缺公开入口。

## 决定

### 1. 菜单:装填着选择器时自动提到菜单之上(不加键、不加开关)

- **选了 Loupe 三招里的「自动提层级」,不抄「放行点击 + 空格钉」**。Vela 的语义和 Loupe 不同:装填 = 用户已宣布「我在指」,这时点击钉住不激活,和选择器在普通窗口上的行为是同一条语义;不需要空格,也就不需要指针轮询(Loupe 放行点击后收不到 mouseMoved,只能 15Hz 轮询指针位置,我们提层级后照常收 mouseMoved,悬停链路一行不改)。
- **行为**:装填着选择器,悬停读链时窗口清单里该点最上层是菜单级窗口(只认两级:主菜单栏 24、弹出菜单 101;Dock、状态项、tooltip 仍不认——`topmostForeignPID` 现在的「不越过浮动层」守卫对坐标点击等其余调用方原样保留,放宽只发生在选择器的取链与钉住上)→ 覆盖窗各层提到 `popUpMenu + 1`,悬停高亮与「点一下钉住」在菜单上生效,钉的是 AXMenuItem 节点;指针挪回普通窗口、菜单收起(下一次悬停读链时清单里菜单没了)、或卸装填,层级自动落回 `floating − 1`。
- **取链与钉住放宽**:`probeChain` / `pinChainLevel` 只服务选择器(全仓各一个调用方:悬停接线 `AppEnvironment.swift:610`、手势解析 `PointingResolving.resolve`),直接在这两处放宽;`ProbedChain` 加一个「最上层是菜单」的标记,悬停读回来时据此提/落层级(`PointingHovering.hoverRead`),清悬停回落。`OverlayWindowing` 协议加 level 读写,测试的假窗记账。
- **菜单开着时怎么进到这一步**:用户先打开菜单,再按住工具键装填(全局热键,Carbon,菜单开着照发——Loupe 实证;真机复验清单见下)。装填状态下点菜单栏开不了新菜单(那一击会钉住 AXMenuBarItem):要换菜单,先松开/卸装填。
- **真机要验**:①他人应用的菜单开着,按 ⌃⌥1 能装填;②提到菜单之上后,菜单上方的悬停高亮与点击真到覆盖窗;③hit-test 在菜单上回 AXMenuItem、链能读到 AXMenu 与应用根;④菜单收起后层级回落跟手;⑤提层级期间记号 x 小窗(独立小面板,`floating − 1`)被菜单压住——接受,菜单收起自然露出。若①不通,退路是给工具键加 CGEventTap 监听(事件抽头在系统派发之前,菜单跟踪拦不住;辅助功能权限 Vela 已有),单独立项再议。

### 2. 框选:装填着按下拖一个矩形,一次钉住框内最多 9 个

- **手势**:选择器按下后拖出超过 8 点(新常量 `selectorDragThreshold`,任务定约 8;截图的 12 不动——截图单击有「取点下窗口整窗」兜底,门槛可以宽,选择器单击就是钉,门槛要收得快)算拖框,松手结算;不到 8 点仍是点选。拖动期间画矩形(与截图拖框同一支画法);滚轮在按住期间不参与(`scrollWheel` 加按住守卫)。
- **收元素:树遍历,不是网格取点**。按下点现读一条链(与悬停同口,含菜单放宽)拿到窗口节点,对该窗口做一次带预算的树遍历(复用 `SnapshotBuilder.build` 的全套护栏:节点/深度/子上限/环检测/`truncated` 标注),墙钟预算 250ms;收上来的可操作元素(可交互角色 ∪ 可 press、enabled、≥2 点——`isElementCandidate` + `element(from:)` 现成过滤)按「与框相交且中心在框内」过滤,按 `(minY, minX)` 排序(从上到下、从左到右),截前 9 个,逐个钉。理由见下「照搬哪些」。
- **上限 9 的事实核结**:一批里指向数现在**没有上限**(见「Vela 现在」);9 是这次为框选新设的,对齐的是旧圈选取点投票的记忆数字与「记号 + 「用户指了」行数」的可读性,也是后续按特征重找等成本的护栏。连点式指向维持不设限。
- **多处落账**:一个框 = N 处指向,按排序连号(共用现有序号计数),每处一根记号(锚在各元素框右下角,截图同款,胶囊不盖元素)、一条「用户指了」行(与点选的元素行同款,渲染零改动——每处就是一个 `tool: .selector` 的 `PointingInput`)、对话草稿里一个指向块,x 撤单处走现有 `remove(ordinal:)`。一个都没收到 → 一条 `target = nil` 的输入(落点框中心),渲染沿用「没认出元素」行,同样零新渲染代码。
- **`AXSnapshotter.pinElements(in:pressedAt:generation:budget:)` 新公开入口**(内部走现成的 internal `pin(element:...)`,批号守卫照旧;`pressedAt` 是评审后补的,见实施记录);控制器一手势多序号(`ResolvedPointing` 从单 target 改 targets 数组,选择器点选路径包一个)。

### 3. ref 失效按特征重找:用的时候发现死了才找,唯一命中才改绑

- **时机与道口**:三工具解析 ref 的那一行统一换成新口——`ElementResolving` 加 `operationalElement(for:)`(默认实现 = `element(for:)`),`AXSnapshotter` 覆盖它:表里有且句柄活着 → 原样返回(快路径零开销);句柄死了(`currentFrame()` 读不出)且该 ref 在钉表里带指纹 → 现场重找。click / scroll / type_text 三处各换一行调用,没有哪个工具单独放行。`ActionTarget.resolve(for:)` 的落点解析**不换**(死句柄也带属主 pid;重找有 AX 预算,不该在每次落点判定上冒一次)。快照与 `find_control` 的 ref 照旧 `staleRef`——要重找的是「钉住的」。
- **指纹**:钉的时候存——角色、标签(现成)+ 开发者标识(钉那一下对钉住的节点多读一次 `kAXIdentifierAttribute`,一次 IPC;悬停链**不**读它,悬停延迟不受影响)+ 父链角色(从应用到钉住节点,链上现成的 roles 反转)。菜单角色(AXMenu/AXMenuItem/AXMenuBar/AXMenuBarItem)不存指纹不重找(Loupe `isTrackable` 同款:菜单是瞬态的,菜单收起就该报失效)。指纹重找只认钉表里的 ref,失败一次记负缓存,解钉或重钉时清,不反复烧预算。
- **打分**(新 `ElementFingerprint`,ScreenContext;照 Loupe `matchScore` 的分数表):候选角色不同 → 出局;标识相同 +100、双方标识都有但不同 → 出局;标签相同 +50;父链角色后缀相等 +10。**过线 = ≥40**(必须有标识或名字层面的命中,不能只靠角色与父链);**唯一 = 最高分减第二名 ≥10**,同分一律不绑——宁可不绑也不能绑错,也不做「同分取近者」(Loupe 那样只是徽章跟错,我们改绑的是动作目标)。
- **范围**:属主应用的焦点窗口树(与 `find_control` 同一个窗口、同一个 `focusedWindow` 注入),DFS 带路径角色,墙钟预算 500ms(一次性兜底,比悬停的 250ms 宽、比观察的 600ms 紧)。多窗口搜索记进「没做的」。
- **改绑与回执**:过线且唯一 → 钉表与表的句柄同换(摘要沿用第一次的,与「同 ref 再钉」同口径),动作照常执行;`UIElementHandle` 加 `refoundByFingerprint`(默认 false),click / type_text / scroll 的回执在句柄被重找过时追加「(按特征重找到)」。不过线或不唯一 → 照旧报失效,`staleRef` 文案补一句「用选择器对着它重新指一次」。

### 两路一样

三件都不新增入口:菜单与框选长在覆盖窗上(悬停、手势两路共用),重找长在 `AXSnapshotter` 的 ref 解析口上(工具共用),按住说话与对话窗口两路行为一致,不依赖键盘焦点。

## 照搬哪些、哪里有意不同

- **照搬 Loupe**:菜单的窗口层级判定口径(主菜单栏 24、弹出菜单 101、tooltip 200 不算)与「提到菜单再高一级」;框选的树遍历 + frame 过滤 + 阅读排序 + 「触碰就算」的宽收(我们用「中心在框内」更严一档);指纹的分数表(标识 100 / 名字 50 / 文字 40 / 父链 10)与 40 分过线;菜单角色不追。
- **有意不同**:
  - 菜单:Loupe 提层级同时**放行点击**(菜单保持可用)、空格钉;Vela 提层级后**接管点击**(点一下 = 钉),因为装填本来就是接管语义,不需要空格键、不需要指针轮询、不需要「只在悬在菜单上时注册热键」。代价是装填状态下菜单只能钉不能用,要操作菜单先卸装填。
  - 框选:预算 250ms(任务定)对 Loupe 的 10 秒/12000 节点——我们没有拖动期间的渐进高亮,松手才结算,预算紧但够用;`truncated` 如实标注是现成的。
  - 指纹: Loupe 每 1 秒主动巡检 + 全窗口搜索(它要跟住徽章);Vela 只在「用 ref 发现死了」时找一次、只搜焦点窗口——ref 是动作目标,找错代价比徽章跟错大,故加「第二名差 ≥10」的唯一性门槛,且不做同分取近。
  - Loupe 指纹读标识用单属性读 + 过滤动作名正则;Vela 在钉与重找 DFS 各自的批量读里带上标识(一次 IPC 不变),动作名过滤照抄正则。
- **比 DSH 多的**:按特征重找本身(DSH 只有「报错让模型重读」)。**照 DSH 的**:错误消息里写清下一步怎么自救(staleRef 补「用选择器重指」)。

## 没选的

- **按住一个键临时提层级**(候选 a):热键中心做得了「按住」(`keyDown`/`keyUp` 现成),但装填本身已经是「按住工具键」——同一个键既是装填又是提层级时,「按住」不提供新信息;再加一个键(空格之类)要注册全局键、与打字抢键(会话期间批次开着时空格被吃),还得处理「松键回落」的状态机。自动提层级用装填态当开关,一样满足「先开菜单、再装填」。
- **工具胶囊 / 小条加「盖住菜单」开关**(候选 b):菜单开着时那一击多半先把菜单点了收回去——菜单跟踪对别的应用的窗口点击的行为不可控,开关恰恰在最需要的流程里不可靠;还多一次点击。
- **网格取点做框选**(收元素另一路):每点只回最深一个节点,网格之间的小控件必漏;N 点串行 hit-test + 爬级把 250ms 摊薄到每点十几毫秒,超时率比一次树遍历高;换来的只是「与现有取节点同一招」,而树遍历的护栏(`SnapshotBuilder`)本来就是现成的。
- **菜单开着时用 CGEventTap 抢键盘焦点类方案**(Vela 覆盖窗成为键盘窗口之类):动 ADR-0019「覆盖窗绝不夺焦点」的红线,不做。

## 没做的与已知限制

- 装填状态下不能开新菜单、不能操作已开的菜单(点菜单 = 钉);要导航菜单先卸装填。Loupe 能两者兼得,靠的是空格键 + 指针轮询,我们不抄(见「有意不同」)。
- 框选收满 9 个且树遍历截断时,「可能还有」不标注(`PointingInput` 没有这一位;`find_control` 有,框选没有)。
- 框选跨两个应用时只收按下点所在窗口一棵树;跨应用框选不做。
- 重找只搜属主应用的焦点窗口;元素挪去了同一应用的另一个窗口(窗口关了又开)找不到,照旧报失效(Loupe 是全窗口搜,预算与风险都大一截,先不做)。应用级的钉住(AXApplication 节点,选择器滚到顶)也不重找:应用节点不在焦点窗口树内,与改动前一致。
- 提层级期间 Dock 不在放宽名单里:指针悬在 Dock 上不提层级(Dock 在普通层级之下、照旧可点);菜单开着且指针在菜单上时 Dock 被覆盖窗盖住,极短时间不可点,收起即恢复。
- 记号 x 小窗在菜单开着时被压在菜单下(见决定 1 的真机清单 ⑤)。
- 悬停不高的浮动面板(普通层之上的 HUD 等)照旧不认——ADR-0050「没做的」第 4 条,这次只放宽菜单两级。
- 指针在 Vela 自己的菜单上(状态栏菜单等)时悬停冻结在最后一条链上:全局监视不收自家事件,菜单又盖住覆盖窗的 tracking area,两路都收不到——高亮不动、不误提层级,菜单照常可用,收起后下一次移动恢复。无害,记在这里免得当成缺陷(评审第二轮补记)。

## 真机要验的

①他人菜单开着按工具键能装填(Carbon 热键在菜单跟踪期间照发;不通则走 CGEventTap 退路);②**第一次「提」能不能发生**(评审抓到的机制缺口,见实施记录「评审第一轮」):装填选择器后把指针移到菜单栏上、或移到已经开着的菜单上,覆盖窗应当自己提到菜单之上——菜单项上出现悬停高亮与卡;此时点一下是钉住,不是选中那一项;③提上去之后菜单上方悬停与点击真到覆盖窗(他人菜单跟踪对鼠标的截留);④菜单上的 hit-test 回 AXMenuItem;⑤菜单收起层级回落跟手;⑥框选拖框的画法与 9 个上限的记号排布;⑦重找的「按特征重找到」回执在真应用的界面上肉眼核对一遍。

## 验收

① 开着 Safari 的菜单,按住工具键装填:指针移到菜单项上高亮与卡照常,点一下钉住的是 AXMenuItem(菜单不收、项不触发);松开工具键菜单照常可用。② 装填着拖一个矩形框住一排按钮:松手后各元素各钉一处、按从上到下从左到右连号,「用户指了」每元素一行;框住空白处只有「没认出元素」一行;框住超过 9 个只收 9 个。③ 钉住一个按钮后让界面变掉(用脚本挪窗/改内容),`click(ref:)` 在唯一命中时改绑执行且回执带「按特征重找到」;界面上有两个长得一样的候选时不绑、照旧报失效并提示重指;菜单项钉住的 ref 在菜单收起后照旧报失效(不重找)。④ 三件在按住说话与对话窗口两路行为一致。①②③有测试,观感要用户真机看。

## 估算

产品代码约 470 行,测试约 400 行。

| 文件 | 产品 | 内容 |
|---|---|---|
| `Sources/ScreenContext/PointResolver.swift` | ~15 | `ProbedChain.topmostIsMenu`;`topmostForeignPID` 加菜单级参数(纯函数) |
| `Sources/ScreenContext/AXSnapshotter.swift` | ~120 | 取链/钉住放宽;`pinElements(in:generation:budget:)`;`operationalElement` + 重找 DFS + 改绑 + 负缓存 |
| `Sources/ScreenContext/ElementFingerprint.swift`(新) | ~80 | 指纹值 + 打分 + 唯一性判定(纯函数) |
| `Sources/ScreenContext/PointingPinTable.swift` | ~15 | `PinnedEntry.fingerprint` |
| `Sources/ScreenContext/AXSnapshot.swift` | ~8 | `AXNodeInfo.identifier` |
| `Sources/Session/Pointing.swift` | ~25 | `.selectBox(CGRect)` 手势 |
| `Sources/Vela/Pointing/PointingOverlay.swift` | ~40 | 手势分支与 8 点门槛;`setMenuRaised`;`OverlayWindowing.level` |
| `Sources/Vela/Pointing/PointingOverlayView.swift` | ~15 | 拖框画矩形;滚轮按住守卫 |
| `Sources/Vela/Pointing/PointingHovering.swift` | ~15 | 读回来提/落层级,清悬停回落 |
| `Sources/Vela/Pointing/PointingController.swift` | ~70 | 一手势多序号结算;`ResolvedPointing.targets`;`.selectBox` 的解析 |
| `Sources/CommonTools/ClickTool.swift` / `ScrollTool.swift` / `TypeTextTool.swift` / `BuiltinTools.swift` | ~25 | 三处换 `operationalElement`;回执标注;`staleRef` 文案 |

测试:`Tests/ScreenContextTests/`(窗口清单纯函数、`PointingTests` 取链放宽、新指纹打分表、钉表指纹)、`Tests/VelaTests/PointingOverlayTests`(手势分支、提/落层级)、`PointingHoveringTests`(菜单链的层级切换)、`PointingControllerTests`(框选多钉、序号与排序)、`Tests/CommonToolsTests/`(重找回执与不绑路径),约 400 行。打分表用变异验证(标识不同仍 +100、同分也绑,各红一次)。

## 替用户定的(他还没过目)

- 菜单走「自动提层级」,不是按住键也不是开关(理由见「没选的」);放宽只认主菜单栏与弹出菜单两级,状态项、Dock、tooltip 不认。
- 框选门槛 8 点(任务原话「约 8」),与截图的 12 分开;收元素用树遍历,不用网格取点。
- 上限 9 是新设的(现状无上限),连点式不设限。
- 重找预算 500ms、只搜焦点窗口、不唯一就不绑;钉的时候多读一次标识属性。

## 实施记录

2026-12-30 实现,分支 `feature/pointing-selector-rest`(提交见 `git log`),未合并。`git feat-test` 全绿,原文:

```
🧪 改动牵连到 560 条测试,在 9 个模块里
   AgentCoreTests:Test run with 21 tests in 1 suite passed after 0.015 seconds.
   CommonToolsTests:Test run with 62 tests in 14 suites passed after 0.192 seconds.
   EventCoreTests:Test run with 1 test in 1 suite passed after 0.008 seconds.
   RemoteBridgeProtoTests:Test run with 2 tests in 1 suite passed after 0.004 seconds.
   ScreenContextTests:Test run with 105 tests in 19 suites passed after 0.065 seconds.
   SessionTests:Test run with 27 tests in 6 suites passed after 0.030 seconds.
   TaskBoardTests:Test run with 1 test in 1 suite passed after 0.004 seconds.
   TestTempRootTests:Test run with 1 test in 1 suite passed after 4.387 seconds.
   VelaTests:Test run with 340 tests in 67 suites passed after 100.049 seconds.
```

打分表变异验证(「标识不同仍加分」「同分也绑」)各红过一次,原文已记在任务报告里,已还原。真机要验的清单(上一节 ①–⑦)原样保留,未上屏验证。

评审必须修(下文「评审第一轮」)之后 `git feat-test`:牵连到 564 条测试、9 个模块全绿(VelaTests 344 条,多出的四条是全局鼠标监视的测试),编译无警告。评审建议一并做完(第二个提交)之后 `git feat-test`:牵连到 566 条、9 个模块全绿(ScreenContextTests 106、VelaTests 345,多出的是取链点与「批没了不放记号」两条),编译无警告。

**行数实况**(全分支三个提交合计——原实现 + 评审必须修 + 评审建议,相对分支基点:产品 +706 / −139,测试 +1007 / −14;其中后两个提交合计产品 +204 / −91、测试 +207 / −17;第一版交付时是产品 388、测试约 560;估算 470 + 400):

| 文件 | 实况 | 内容 |
|---|---|---|
| `Sources/ScreenContext/ElementFingerprint.swift`(新) | +101 | 指纹值 + 打分 + 唯一性 + 标识稳定化(纯函数) |
| `Sources/ScreenContext/PointResolver.swift` | +52 / −10 | `ProbedChain.topmostIsMenu`;`menuLevels`(取系统常量);`topmostForeignPID(allowMenu:)`;`topmostIsMenuWindow`;遍历抽成 `topmostForeignEntry` |
| `Sources/ScreenContext/AXSnapshotter+Pointing.swift` | +172 / −6(312 行,原 147) | 取链放宽并带回标记;`pin` 存指纹(锁外单读标识);`pinElements(in:pressedAt:)` + `chainProbePoints`(按下点优先)+ 元素上限放到节点上限;`boxCaught`(纯函数);`operationalElement` + 重找 DFS + 改绑 + 负缓存 |
| `Sources/ScreenContext/PointingPinTable.swift` | +21 / −3 | `PinnedEntry.fingerprint`;`handle` 可换;`rebind` |
| `Sources/ScreenContext/AXSnapshot.swift` | +5 / −2 | `AXNodeInfo.identifier` |
| `Sources/ScreenContext/AXSnapshotter.swift` | +24 / −6(638 行,超标是旧账) | 批量读带 identifier(下标 15);`builder`/`reader`/`focusedWindow` 放宽 internal;`refindFailures`;`operationalElement` 默认实现;`UIElementHandle.refoundByFingerprint`;`AXElementHandle` 字段 |
| `Sources/Session/Pointing.swift` | +8 / −3 | `.selectBox(box:pressedAt:)` |
| `Sources/Vela/Pointing/PointingParts.swift` | +3 | `PointingMarker.anchor` |
| `Sources/Vela/Pointing/PointingGlobalMouse.swift`(新) | +27 | 全局鼠标监视的注入口 `GlobalMouseWatching`(评审必须修) |
| `Sources/Vela/Pointing/PointingOverlay.swift` | +104 / −9(485 行) | 手势分支与 8 点门槛(`selectorDragThreshold`);`baseOverlayLevel`/`menuRaisedLevel`;`setMenuRaised` / `applyMenuLevel`;`OverlayWindowing.level`;全局监视的装 / 拆 / 喂悬停;坐标换算 |
| `Sources/Vela/Pointing/PointingOverlayView.swift` | +15 / −9 | 拖框画矩形(与截图同一支);滚轮按住守卫;drawMarkers 用 `marker.anchor` |
| `Sources/Vela/Pointing/PointingHovering.swift` | +8 / −2 | `hoverRead` 提/落层级;`clearHover` 落回 |
| `Sources/Vela/Pointing/PointingController.swift` | +59 / −73(434 行) | `ResolvedTarget`/`ResolvedPointing.targets`;框选在途不发号;settled 多处连号、每处先核批 |
| `Sources/Vela/Pointing/PointingResolving.swift`(新) | +74 | `PointingResolving` 各口(从控制器挪出) |
| `Sources/CommonTools/{Click,Scroll,TypeText,BuiltinTools}.swift` | +33 / −16 | 三处换 `operationalElement`;回执标注(`notingRefound`);`staleRef` 补「或用选择器对着它重新指一次」 |

**与方案的出入**:

1. **手势只带框,取链点用框左上角**——第一版如此,评审后已补上。原委:方案正文说「按下点现读一条链拿窗口节点」,但公开入口按方案定为 `pinElements(in:generation:budget:)`,框(归一正矩形)表达不了按下点;第一版内部用 `box.origin` 取链,从右下往左上拖、框的左上角越过窗口边界时会收错窗口那棵树。现在手势是 `.selectBox(box:pressedAt:)`,取链先按下点、读不到链再退框左上角(`chainProbePoints`,纯函数有测试),`pinElements(in:pressedAt:generation:budget:)`。
2. **`PointingMarker` 加了可选 `anchor`**。方案要「每处一根记号,锚在各元素框右下角」,同一手势的多处记号锚各不相同,而 `PointingMarker` 的锚原来自 `gesture.anchor`(一个手势一个值);加 `anchor: CGPoint?`(nil = 手势代表点),点选路径不变。
3. **框选钉的指纹不带父链角色**。父链角色取自悬停链(方案「链上现成的 roles 反转」),框选的树遍历没有现成父链;框选钉的 `pathRoles` 为空(后缀比较不加分),重找只靠标识与标签——宁缺勿错。
4. **顺手修了一个 ADR-0050 的隐性 bug**:覆盖窗滚轮入口的 `event.momentumPhase == .none` 恒为假(`momentumPhase` 的类型是 `NSEventPhase`,`.none` 被解析成 `Optional.none`,真滚轮事件根本进不了换层级)。改成 `== []`,ADR-0057 的滚轮按住守卫才能落在真的滚轮事件上;真机上滚轮换层级是否一直靠这条入口,合并后请留意。
5. **测试小名堂**:滚轮测试用 `CGEvent(scrollWheelEvent2Source:)` 包 `NSEvent`(AppKit 没有滚轮便捷构造器);`bindingIndex` 对「只有一个过线候选」直接绑(没有第二名可比),不是「不绑」。

**评审第一轮(2026-12-30,独立评审)**:必须修一条——菜单提层级的触发在机制上够不着事件。

- **问题**:`setMenuRaised(true)` 的唯一触发源是悬停读链带回「最上层是菜单」,而悬停的唯一入口是覆盖窗视图的 `mouseMoved`(tracking area)。没提层级时覆盖窗在 `floating − 1`(2),主菜单栏 24、弹出菜单 101 压在它上面——指针在菜单上时事件全被菜单窗口收走,覆盖窗一条也收不到,「提」在生产里一次都发生不了;连带验收①「点一下钉住 AXMenuItem」到不了(那一击会真的选中菜单项)。决定 1 里「提层级后照常收 mouseMoved、悬停链路一行不改」对「提上去之后」成立,对「第一次怎么提上去」不成立。测试红不了:`hoverMenuLevelSwitch`、`menuLevelRaiseAndDrop` 都是直接把菜单链塞给视图逻辑,绕过了事件到达性。
- **修法**:装填选择器期间挂全局鼠标移动监视(`NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved])`,只收别的应用里的事件、不截留;Vela 自己窗口上的事件照旧走 tracking area,两条路喂同一个 `hoverMoved(to:)`——节流、读链、提/落仍一行不改)。注入口 `GlobalMouseWatching`(`Sources/Vela/Pointing/PointingGlobalMouse.swift`,`install` / `remove` 两个闭包,产品默认接 `NSEvent`,测试给假件记账);只活在意装填期间——换工具、卸装填、开新批、全收各拆一次,令牌置 nil、重复拆安全,回调先核选择器还装填着;系统装不上(回 nil)不记令牌,下一次装填再试。全局事件没有窗口,`locationInWindow` 就是 AppKit 全局坐标(底左原点),与 tracking area 那一路的终点同一坐标系,换算走同一个 `screenPoint(fromAppKit:)`。
- **顺带(评审建议里的一两行)**:`syncLayers` 末尾按当前提/落状态重写一遍层级(提着层级时插拔显示器,新建的层不再落在建窗层级);`menuRaisedLevel` 改取 `NSWindow.Level.popUpMenu.rawValue + 1`。
- **测试**(`Tests/VelaTests/PointingOverlayTests.swift`):装恰好一次与各路径拆(`globalMouseFeedLifecycle`)、经喂入口的提与落(`globalMouseFeedRaisesMenuLevel`:喂进菜单链各层到 102、换普通链落回 `floating − 1`、卸装填后喂直接丢)、坐标换算纯函数(`globalMouseLocationConversion`)、装不上再试(`globalMouseFeedRetriesWhenInstallFails`)。
- **变异验证(把语句注释掉后只跑这几条,按函数名过滤)**:注掉「装」→ 生命周期那条 8 处、提/落那条 2 处红;注掉全收路径的「拆」→ 从「全收」那步起 4 处红;注掉换工具路径的「拆」→ 从「换工具」那步起 6 处红。都已还原。
- **两个坑(记给以后)**:在语句前插一行 `return` 不是变异——Swift 把紧跟 `return` 的表达式(换行也算)当成它的返回值,那条语句照常执行,只多一条编译警告;停掉语句要把它注释掉。Swift Testing 的测试编号只用函数名(`Module.Suite/函数名()`),`@Test("中文名")` 的显示名不在里面,`swift test --filter` 按显示名或写错的函数名过滤会「0 条、退出码 0」,看着像全绿——先核「Test run with N tests」的 N(`git feat-test` 自己核条数,不会出这事)。
- **留给真机 / 没做**:全局监视在别的应用菜单跟踪期间是否照发,只有真机能定(真机清单 ②);若不发,退路是装填期间不高于 10 Hz 的有上限轮询(`NSEvent.mouseLocation`,指针没动不重复读链)。悬停探测一次读拷三份窗口清单(评审建议,不致命)没改。
- **评审第二轮(2026-12-30,同一位评审,只看修复的两个提交与合并)**:结论「能合并」,没有必须修;三条变异的红点数与测试里的断言逐一对账吻合,合并 develop 只带入测试与可见性的微调。留下的三条建议已在这个提交里带上:行数表的口径(全分支三提交合计,不是「两个提交」)、覆盖窗类注释前的空行、自家菜单上悬停冻结这条补进「没做的」。它另留一条保留:全局监视事件的 `locationInWindow` 是 AppKit 全局坐标,依据的是文档口径,没有编译器级的证据——真机清单 ② 若发现坐标不对,退路是换 `NSEvent.mouseLocation`。
- **评审的不挡合并的建议,一并做了(第二个提交)**:①框选手势带按下点,取链先按下点(见「出入」1);②`pinElements` 的树遍历把元素上限放到与节点上限同量级(快照默认的 80 个是给模型看的元素行数,大窗口里排在后面的元素会静默收不到;节点 / 深度 / 子上限 / 墙钟照旧);③`menuLevels` 与 `menuRaisedLevel` 改取系统常量(`CGWindowLevelForKey(.mainMenuWindow / .popUpMenuWindow)`、`NSWindow.Level.popUpMenu`),不再写死 24 / 101;④结算多处时每一处先核批还在再放记号、写账(报上一处的回调里批没了,后面几处不放记号、不占号——原先先放记号后查批,会留一根无账的记号,`selectBoxStopsWhenBatchGoesMidway` 锁住);⑤`PointingResolving` 挪到自己的文件(`PointingResolving.swift`,控制器 501 → 434 行);⑥`refoundNoteOnlyOnSuccess` 补上「落到坐标点击那条回执带标注」的变体(原先 `frame = nil` 在兜底前就返回了,测试名说的那半句没被断言到)。

**没做的**(同方案「没做的与已知限制」;评审后补记了「应用级的钉住不重找」):跨窗口框选、9 个截满的「可能还有」标注、多窗口重找、提层级期间 x 小窗仍被菜单压住。


