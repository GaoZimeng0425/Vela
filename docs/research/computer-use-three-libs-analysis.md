# 三仓 computer-use 库对比与 Vela 借鉴清单(agent-desktop / open-computer-use / cua)

> 调研时间:2026-11-08。对象:本地三仓实读(`~/Documents/Learn/macos/agent-desktop`、`open-computer-use`、`cua`,三份代理深读报告 + 对 Vela 手线 20 项逐条审计比对)。
> 用途:① 回答「三家技术实现差在哪」;② 产出 Vela computer-use 必须借鉴清单与小票切分**素材**(未拍板)。第五节小票切分**待用户拍板**后进 Ruflo 流程。
> 相关:ADR-0011(AX 优先点击)、ADR-0019(指点工具栏)、10-21 两笔待批小票(帧契约验证/黑帧检测)。

## 一句话结论

三家全部收敛在「AX 树感知 + AX 语义动作执行 + 决策大脑 100% 外置」的公共范式(源码均无内置 LLM),差异押在**感知纯度、执行兜底深度、产品边界**三个正交轴上;Vela 手线骨架与三家同构且部分领先,缺口集中在**输入路径档位太窄、错误回报不诚实、大窗口上下文必然截断**三类,外加 10-21 两笔旧账未落地。

## 一、三仓对比速览

| | agent-desktop(Vercel Labs) | open-computer-use(iFurySt,下称 ocu) | cua(trycua,30k★) |
|---|---|---|---|
| 语言 | Rust workspace | Swift 为主(Go 做 Win/Linux 实验) | Rust 为主 + UniFFI 四语言 |
| 入口 | CLI(56 命令)+ MCP stdio + C FFI | MCP stdio + CLI + app-agent 代理 | CLI/SDK + MCP + Spaces 桌面产品 + 沙箱 daemon |
| 感知 | **纯 AX 树零截图** | AX 树 + SkyLight SPI 窗口截图 | AX 树 + 截图,一次调用合并返回 |
| 决策 | 完全外包 | 完全外包 | 完全外包(bring your own agent) |
| 执行 | AX 默认,CGEvent 要政策开闸 | AX → postToPid → **sky_click(SkyLight 私有)** | 四级阶梯 element→pixel→page(CDP)→foreground |
| 跨平台 | macOS/Win/Linux 三 adapter | macOS 成熟 | 三平台成熟(含 Wayland 特化) |
| 定位 | "工具不是 agent,循环在你那" | Codex computer-use 开源对齐复刻 | "卖电脑与操控层,不卖大脑"全家桶 |

**差异轴展开**:

1. **感知纯度**:agent-desktop 纯语义(省 token、可验证、不需多模态);cua/ocu 混合——理由见 cua `how-cua-driver-works.mdx`:"the screenshot says which one, and shows what the tree omits or gets wrong"(树会漏、自绘控件/Canvas/Electron 半残树)。ocu 截图最讲究:WindowServer 私有 SPI `SLSHWCaptureWindowList` 抓**目标窗口**(被遮挡/其他 Space 也行,10–40ms),失败回退 ScreenCaptureKit;截图 base64 塞 MCP image block 给宿主多模态模型,本地均无 OCR。
2. **执行兜底**:agent-desktop 把力气花在可靠性语义(CLICK_CHAIN 阶梯每步政策门控+交付证据、交付语义 delivered/not、读失败四分类、mutation classifier、机器级输入租约);ocu 挖最野——逆向 SkyLight 私有事件(sky_click 让被遮挡窗口收点击)、app-agent 架构(TCC 权限归 .app)、Locked Use 锁屏代操作;cua 四级阶梯+每动作 effect 分级(confirmed 只授予 AX 回读验证过的动作)+ escalation 建议。
3. **产品边界**:Vercel 卖自家生态的手和眼(纯库);ocu 赌协议对齐+能力下限;cua monorepo 约 47 crate,操控只是其一(还有 Lume VM、Spaces FSL 产品、bench、CUA-S1 小决策模型)。

三家与 Vela 的关系:全是「无脑」工具库,可经 MCP 接为 Vela 执行层(Vela 站宿主位);cua treeMarkdown `[N]` 编号与 Vela `[eN]` 表同构。

## 二、Vela 手线现状(2026-11-08 审计)

**已就位、不用再抄**:

- 稳定 ref 编号:`RefAllocator` 按元素身份跨快照保号、绝不复用(`ScreenContext/AXSnapshot.swift:99-148`)——比 cua 的 `snapshot_id:N` 限定还稳;
- 每轮重采(动作前置观察)、[eN] 表 + 6000 字符观察预算(`Session/ScreenSensor.swift:35`);
- press 三态:`PressOutcome { pressed / unsupported / uncertain }`(`ScreenContext/AXSnapshotter.swift:9-13`,uncertain=可能已入队禁止补点);
- AX 批量读(`LiveAXReader` 每节点一次批量 IPC)+ 全局 1s messaging timeout(`AXSnapshotter.swift:74`)+ 600ms 墙钟;
- Electron 探测跳 AX 写(`TextInjector/TextInjector.swift:39-48` + axHostile 名单)+ `AXManualAccessibility` 预热(`AXSnapshotter.swift:239-243`);
- Unicode 打字切段、AX 写读回验证一次(`TextInjector/Channels.swift:14-19`)、密码框字段跳写(`TextInjector.swift:75`);
- 坐标点击先活体 hit-test 改道语义点击(`AXSnapshotter.element(at:)` + `PointResolver.swift:163-189`,pid+几何+z 序判定,不信缓存)。

**缺口**(逐项见第三节):环检测、postToPid、Secure Input、竞争检测、action_sent 覆盖面、深度上限、黑帧/帧契约消费(旧账)、actionability 轮询、定向查询、动作能力广告、封闭词表、agent 光标。

## 三、必须借鉴清单(四档)

### 第一档:正确性与安全(不做会做错事)

**1. postToPid 定向投递——补上输入阶梯中间档**
- 借什么:ocu `InputSimulation.swift:70-80`,click 阶梯 `auto = AX 序列 → CGEvent.postToPid 定投(公共 API,不动用户光标不抢前台)→ 全局 HID`(`ComputerUseService.swift:743-759`);键盘主路径同走 postToPid。
- Vela 现状:全仓只有 `.cghidEventTap` 全局(`Tools/CGEventPoster.swift:113-138`、`TextInjector/EventPoster.swift:34-36`),坐标兜底必然劫持用户物理光标——人机同场语音场景的真实冲突。
- 落点:`CGEventPoster` 加投递档位;click 坐标路径在 hit-test 改道失败后、全局 tap 之前插入;键盘路径同理评估。
- 注意:postToPid 非私 API 但部分应用不理会,做成阶梯一档而非替换;sky_click(SkyLight 私有注入)维持不抄。

**2. Secure Event Input 检测**
- 借什么:系统级 Secure Input 开启时(密码管理器/登录框)合成键盘事件被系统静默丢弃;Carbon `IsSecureEventInputEnabled()` 为公共 API(10-17 Peekaboo 调研就点名,至今未加)。
- Vela 现状:只检测 AX 层 `kAXSecureTextFieldSubrole`(`TextInjector.swift:75`)——字段类型,非系统安全输入态;type_text 会"成功"打出零个字。
- 落点:EventPoster 发键盘前查一次,开着重试后明确报失败。

**3. 用户物理输入竞争检测**
- 借什么:`CGEventSource.counterForObjectType` 动作前后比对计数器,人在动键鼠就停手(Peekaboo 清单第 4 条,三仓同款思路)。
- Vela 现状:HotkeyCenter 之外对用户输入零感知;语音场景用户边说边动鼠标,agent 同时注入是真实竞争。
- 落点:CGEventPoster/EventPoster 动作前后各读一次 counter,变化即报 conflict 并跳过该步。

**4. action_sent 审计补全到所有 mutating 工具**
- 借什么:cua 每动作响应带 `effect: confirmed / unverifiable / suspected_noop` + escalation 建议("该应用不理后台事件,建议升级前台")(`how-cua-driver-works.mdx:38-56`);"confirmed" 只授予 AX 回读验证过的动作。
- Vela 现状:只有 press 三态;坐标 click / type / scroll / press_key 的 CGEvent 路径 fire-and-forget,poster 发完恒返回 true(`CGEventPoster.swift:122,131,139,158`)——向模型撒谎。10-21 第三张小票至今只落了 press 一个点。
- 落点:每个 mutating 失败回答「事件可能已下发吗」,非幂等绝不盲重试;ToolResult 扩 effect 字段(`AgentCore/Tooling.swift:68-82`)。

**5. AX 树遍历环检测**
- 借什么:agent-desktop `crates/macos/src/tree/query/traversal.rs:67-80`,元素指针集合,命中即跳过并计数。
- Vela 现状:`visited` 只是节点计数器(`ScreenContext/AXSnapshot.swift:197`),环靠 nodeBudget=1500 兜底——有环时预算耗在重复子树,**大窗口真内容被静默挤掉**。
- 落点:SnapshotBuilder DFS 加 CFHash/ObjectIdentifier 集合,十几行。

### 第二档:可靠性工程(工作量小收益直接)

**6. 补设 `AXEnhancedUserInterface`**——ocu 两个属性都设(`AccessibilitySnapshot.swift:537-538`),部分 Chromium 版本认后者;Vela 只设 `AXManualAccessibility`(`AXSnapshotter.swift:239-243`)。一行。

**7. 黑帧/纯色帧检测 + 帧契约消费(旧账,10-21 待批)**
- `capturedAt` 已记录但全仓无消费(`ScreenContext/PublicAPI.swift:18-19`、`AgentCore/Conversation.swift:10`);黑帧检测无(`ScreenCaptureKitCapturer.swift:58-60` 失败仅返回 nil)。
- 借 agent-desktop 的**窗口身份 = 句柄 + 进程代 token** 概念(`CONCEPTS.md` Window Identity)防 PID 回收污染判定——Vela 会话有 30 分钟延续窗,风险真实。
- ocu 证明 SkyLight 私有 API 可做 AX↔CGWindowID 硬绑定(`AccessibilitySnapshot.swift:229-232`),但 Vela"动作时活体 hit-test"路线本身安全,私 API 只作可选增强。

**8. actionability 轮询代替固定 sleep**
- 借什么:cua/agent-desktop Auto-Wait(最长 5s 轮询元素 enabled/visible 再动手;agent-desktop `CONCEPTS.md:185-190`)。
- Vela 现状:type_text 聚焦后固定睡 80ms(`Tools/BuiltinTools.swift:156`);快照时过滤 disabled(`AXSnapshot.swift:255-257`)但**动作时不复查**——拍快照到执行之间界面一变就点空。写后读回也只有 TextInjector AX 通道一次(`Channels.swift:14-19`),应通用化(cua "confirmed" 只授回读验证)。

**9. 树预算补深度/子节点上限**——Vela 有 nodeBudget/elementBudget/墙钟,无最大深度和单节点子上限;cua 默认 depth=25(`platform-macos/src/ax/tree.rs:32`),Peekaboo 当年定过 depth=12。深链会先耗光预算。

### 第三档:模型可用性(上下文效率)

**10. 定向查询工具**
- 借什么:ocu `query`(不渲染整树,500 节点/2s 有界 BFS 按文字/角色搜,`ToolDefinitions.swift:88-105` + `TargetedQuery.swift`);agent-desktop drill-down(从 ref 只读子树 `--root`)。
- Vela 现状:每轮整窗 DFS + 6000 字符观察包,**Xcode/浏览器级窗口必然截断,模型看不到目标控件**;look 是视觉问答不是 AX 搜索(`Tools/LookTool.swift`)。
- 落点:加 `find_control(text:)` 类工具,复用稳定 ref——模型"搜"而不是"看全表"。

**11. [eN] 表加动作能力广告**
- 借什么:cua treeMarkdown 每元素标 `[actions=[press]]`(`platform-macos/src/ax/mod.rs:4-19`),模型一眼知道能不能点。
- Vela 现状:内部已探测 AXPress 支持(`AXSnapshotter.swift:326,347-351`)**但没渲染进表**——白探测,渲染出来就是白捡的试错减少。

**12. 封闭 role/state 词表**
- 借什么:agent-desktop core 拥有封闭词表 + 三态证据 Known/Absent/Unknown(`CONCEPTS.md:42-71`),跨 app 呈现稳定。
- Vela 现状:`shortRole` 是投影规则非封闭集(`AXSnapshot.swift:63-67`),app 自定义角色以自由文本漏给模型(`Session/Pointing.swift:34` 注释自认);state 只跟踪 enabled。
- 落点:未知角色归 bucket;selected/expanded 等状态并入 [eN] 表。

### 第四档:产品体验(建议考虑,不阻塞)

**13. Agent 光标 overlay**——ocu(SoftwareCursorOverlay + CursorMotionModel)与 cua(cursor-motion/cursor-overlay)**两个独立项目都做了**:agent 动作处画软件光标动画。连锁反应:一旦上了第 1 条 postToPid,agent 不再动真实光标,用户反而失去"它在我屏幕哪动"的唯一线索——overlay 从锦上添花变必要反馈。Vela `spikes/gesture-overlay` 有未接入的底子。

## 四、明确不借

| 不借 | 理由 |
|---|---|
| sky_click(SkyLight 私有注入) | 维持 10-21 决策:服务无人值守场景;人机同场 AX+定投+前台三层够;私 API 稳定性不值 |
| JS REPL 接口 | Vela 语音驱动,不是 code-first 宿主 |
| MCP server 形态 | Vela 自带大脑是宿主,不是被调用方(反向:三家可接为 Vela 执行层) |
| CUA-S1 小决策模型 | Vela 有 GLM 主脑,有界小决策暂无场景 |
| 沙箱/VM/Spaces 全家桶 | 明确不做云桌面/遥控 |
| Locked Use 锁屏代操作 | 非语音场景 |

## 五、审计顺带发现:提示词与实现不一致

系统提示词说「编号每轮重排」(`Session/AgentFlow.swift:380`),实现是**跨快照稳定、绝不复用**(`AXSnapshot.swift:97-98`)——提示词在骗模型(以为要重新找元素,实际 ref 稳定可跨轮复用)。**改提示词比改代码急**,归入票 B 顺带修。

## 六、小票切分建议(待拍板)

| 票 | 内容 | 改动面 | 优先级 |
|---|---|---|---|
| A 输入安全批 | postToPid 档位 + Secure Input 检测 + 竞争检测 + action_sent 补全(§3.1–4) | CGEventPoster / EventPoster / BuiltinTools / Tooling | 必须 |
| B 观察批 | 环检测 + AXEnhancedUserInterface + 深度/子节点上限 + 动作能力广告进表 + 修 AgentFlow 提示词(§3.5–6、9、11 + §五) | AXSnapshot / AXSnapshotter / ScreenSensor | 必须 |
| C 旧账批 | 黑帧检测 + 帧契约消费 + 进程代 token(§3.7,10-21 原案) | ScreenCaptureKitCapturer / PointResolver | 欠账 |
| D 工具面批 | find_control 定向查询 + actionability 轮询/写后读回通用化 + 封闭词表(§3.8、10、12) | BuiltinTools / AXSnapshotter | 高价值增量 |

A/B 是"必须",C 是"欠账",D 是"增量"。agent 光标 overlay(§3.13)暂不进票,等 postToPid 落地后按产品节奏单议。

## 七、ub-mode 复核(2026-11-08,同日补)

按「一个决定一处 / 非法状态不可表示 / 先减后加」复核全部小票:

- **架构判断**:Vela 结构(1 executable + 16 library 真SwiftPM target)已是要的形状,不动;病在词汇——「动作生效了吗」活在四套词表(PressOutcome/InjectionOutcome/QuitOutcome/ToolResult.ok),且 ok:Bool 把三态折叠成二值=非法状态可编码。**方向:结构不动,词汇收权**——AgentCore 拥有唯一效果词表(confirmed/unverifiable/possibly-delivered-禁重试),ScreenContext 拥有观察词表(封闭 role/state+动作广告);不拆包、不外置 harness(Vela 是宿主物种,非工具库)。
- **票 A 顺序修正**:先改 ToolResult 数据形状(效果词表),再加 postToPid 档位——否则新档位 outcome 又成 ad-hoc。CGEvent.post 无回执,词表不是假装验证,是诚实标 unverifiable。
- **票 C 减一项**:四连验证中「投影一致」F1 已结构性解决(像素=点 1:1),实际做三件:capturedAt 过期消费 + 显示器拓扑指纹 + 属主校验(属主校验不可省:活体 hit-test 管"元素新鲜",管不了"意图错位")。
- **单选建议**:四张只批一张则批 B(观察 schema 地基 + 纯减法修提示词)。

## 八、第一步实施范围(票 A-1:统一效果词表)——已拍板方向,待 Ruflo 开工

**为什么先做它**:效果词表是后续一切的数据形状——postToPid 新档位的回报、action_sent 补全、四套旧词表的归宿全挂在这;先改形状再写逻辑(§七 ub-mode 复核)。

**目标**:AgentCore 拥有唯一「动作效果」词表,全部 mutating 工具返回映射其中;**本票纯结构重构,不改任何对模型可见的行为**(CGEvent 路径暂按现状映射,诚实化留给 A-2)。

**词表形状草案**(命名与分档由架构阶段定稿,此处定的是语义分档):

```swift
// AgentCore 拥有。重试语义只活在这一处。
enum ActionEffect {
    case confirmed(detail: String)   // 已验证生效(AX 读回比对/API 确认)
    case delivered(detail: String)   // 已投递未验证(API 成功但无回执)——本轮可继续,不可作失败重试依据
    case uncertain(detail: String)   // 结果未知,可能已入队——禁止盲目重试
    case rejected(reason: String)    // 投递前拒绝——可换法安全重试
}
```

**现有四词表 → ActionEffect 映射**(草案):

| 现状 | 位置 | 映射 |
|---|---|---|
| `PressOutcome.pressed` | ScreenContext/AXSnapshotter.swift:9-13 | delivered |
| `PressOutcome.unsupported` | 同上 | rejected |
| `PressOutcome.uncertain` | 同上 | uncertain |
| `InjectionOutcome.injectedAX`(读回通过时) | TextInjector/PublicAPI.swift:4-10 | confirmed |
| `InjectionOutcome.injectedPaste/injectedKeystroke` | 同上 | delivered |
| `InjectionOutcome.skippedSecureField` | 同上 | rejected |
| `InjectionOutcome.failed(reason:)` | 同上 | uncertain / rejected(按投递阶段,实现时逐个判定) |
| `QuitOutcome.quit` | Tools/AppTools.swift:39-46 | confirmed |
| `QuitOutcome.pending` | 同上 | delivered |
| `QuitOutcome.notSent` | 同上 | rejected |
| CGEvent 路径现状(发完即成功) | Tools/CGEventPoster.swift | **暂映射 delivered(A-2 才诚实化,本票不碰)** |

**边界设计(架构阶段需定稿的一点,素材倾向)**:模块内富词表(InjectionOutcome 的通道细节、PressOutcome)**保留**,在 Tools 边界映射成 ActionEffect;ToolResult 增加 `effect` 字段,`ok` 派生自 effect(confirmed/delivered → true)。理由:重试语义只活在一处(收权),诊断细节留在模块本地。反对方案是四表全删直接并表——丢诊断信息,不推荐。

**迁移面**:AgentCore/Tooling.swift(ToolResult)、Tools/BuiltinTools.swift、Tools/AppTools.swift、Tools/CGEventPoster.swift(仅签名)、TextInjector/PublicAPI.swift 与 ScreenContext/AXSnapshotter.swift(仅加映射,不动内部)。

**验收**:①每个映射有单测(逐 case);②现有工具对模型的呈现(detail 文本、ok 语义)与重构前一致——钉住行为改结构;③全仓除映射点外无新依赖方向变化;④swift build + swift test 绿。

**后续顺序**:A-1(本票)→ A-2(action_sent 诚实化+escalation 建议,改模型可见行为,单独票)→ A-3(postToPid 档位,依赖 A-1 形状)→ B → C → D。票 B 里修 AgentFlow.swift:380 提示词一行,可随任一票顺车。

## 九、细节考古差集(2026-11-08 二轮,魔鬼都在细节里)

> 方法:三仓各派「细节考古」代理(agent-desktop 58 条 / ocu 52 条 / cua 46 条,共 156 条微观细节:时序常量、调用顺序、回退链、边界案例),再对 Vela 手线逐条做差集;Vela 侧关键点(press 错误分类、批量读三态、frame NaN、EventPoster flags)已实读源码核实。Vela 行号基于 develop `d2390d9`(A-2 合并后)。

### P0 正确性缺口(会做错事,四件套,建议成票 E「动作正确性批」)

**E1. AXPress 错误分类把「可能已执行」当「不支持」→ 补坐标点击 = 双击**
- Vela 现状:`AXElementHandle.press()`(AXSnapshotter.swift ~:296-306)对 `AXUIElementPerformAction` 的返回:`success→pressed`、`cannotComplete→uncertain`、**其余(failure/actionUnsupported/illegalArgument)一律 `unsupported`**;而 ClickTool 对 `.unsupported` 的处理是 `break 落到坐标点击`。
- 三仓双证:cua(click.rs `press_error_may_have_acted` #3835 实例)——`kAXErrorFailure`/`kAXErrorActionUnsupported` 属于「app 执行了 press 仍返回错误」(Finder 工具栏视图切换器);agent-desktop(ax_mutation.rs)——`Failure` 的 disposition=**uncertain,禁止回退链继续**,`AttributeUnsupported|NoValue` 才是 Uninformative。
- 修法:press() 错误三分类——`success→pressed`;`cannotComplete→uncertain`;`failure/actionUnsupported→uncertain`(可能已执行,禁补点);仅「actions 名单里没有 press」(CopyActionNames 阶段)才是 `unsupported` 可落坐标。名单预查 Vela 已有(未广告绝不 perform ✓),只是结果码分类错。

**E2. 双击没有设置 click state 字段 → app 识别成两次单击**
- Vela 现状:`CGEventPoster.click` 对 clickCount=2 只是循环发两对 down/up(间隔 50ms),**从不设置 `EventField.mouseEventClickState`**。
- 来源:agent-desktop(mouse/mod.rs:146-172)——macOS 判定 double/triple click 靠递增的 `MOUSE_EVENT_CLICK_STATE`,同循环 `set_click_count(down/up, i)`,击内 10ms/击间 30ms;ocu 双击间 60-80ms 同理。
- 修法:click 循环里给每对 down/up `event.setIntegerValueField(.mouseEventClickState, value: Int64(i+1))`;间隔对齐 10/30ms。

**E3. Tools 侧打字不清 flags → 用户物理按住修饰键时,agent 打字变成快捷键**
- Vela 现状:**TextInjector 的 EventPoster 已清**(`keyDown.flags = []` 注释「中和用户按住的修饰键」);但 Tools 的 `CGEventPoster.typeChunk`(RealKeyboardTyping 兜底通道)构造事件后**直接 keyboardSetUnicodeString,没清 flags**——同一个产品两套行为,又是「两套 CGEvent 机制」(ADR-0022 已立案)的病。
- 来源:cua(keyboard.rs)——每次显式 `set_flags(CGEventFlagNull)`,理由:HIDSystemState 源会**继承物理按住的修饰键**;Peekaboo 清单第 3 条同款(10-17 就记过)。
- 修法:typeChunk 两事件加 `flags = []`;顺带 A-2 加的 typeUnicode 路径同查。根治归 ADR-0022 的「统一 CGEvent 发布器」票。

**E4. AXSecureTextField 的 value 无读取门禁 → 密码明文可能进 [eN] 表**
- Vela 现状:`LiveAXReader.read` 无条件批量读 `kAXValueAttribute`,AXSecureTextField 不在 textInputRoles → 走「非 textInput 且 title 空 → label=value.prefix(40)」分支(AXSnapshot.swift element(from:))——若系统对该字段放行 value,密码字符就进了模型观察。
- 来源:agent-desktop(node_attribute_names.rs `safe_attribute_mask`)——**SecureTextField 一律不读 VALUE,role/subrole 任一是即拒**;ocu 同款门禁。
- 修法:LiveAXReader 里 role==AXSecureTextField 时 value 置空不渲染;一行。

### P1 高价值缺口(并入既有票)

**并入 B(观察批)**:
- **B+ Chromium 设 AX 后无 materialize 等待**:Vela `primeChromiumIfNeeded` 设完立即 capture → 首轮常是空树。三仓全部有等待:ocu 30×0.1s 重走(被盖窗口不轮询)、agent-desktop 设 Enhanced 后固定 settle 2s、cua 4s 轮询+空 AXWebArea 不算内容+按 (pid,进程启动时刻) 缓存防 pid 复用。修法:设属性后若树为空且 app 是 Chromium 系,重走 ≤2s。
- **B+ 菜单栏不折叠**:Vela `leafRoles` 把 AXMenuBarItem 排除在叶子外(=展开它的菜单),Chrome 一窗菜单项可吃掉九成节点预算。cua(tree.rs):未选中(`AXSelected != true`)的 AXMenuBarItem 在此截断,菜单栏行追加 `(menus collapsed)` 提示——选中即展开,点菜单栏项天然两段式。修法一行判定。
- **B+ children 只读 AXChildren**:Vela LiveAXReader 只批量读 `kAXChildrenAttribute`,Outline/List/Table/Browser 的行在 AXRows/AXVisibleChildren 里时全漏。ocu:AXVisibleChildren 优先,否则 [AXChildren, AXRows, AXContents] 依序合并去重;agent-desktop:AXChildren 空且 Available 即停(**空数组=确无子,不得再读 AXContents 把别人的子接上**),分页 128/页。
- **B+(已有)AXEnhancedUserInterface + 环检测 + 深度上限 + 提示词修正**不变。

**并入 D(工具面)**:
- **D+ open_app 无就绪等待**:Vela `open -a` 退出码 0 即报「已打开」,模型下一轮立刻点击常落空。agent-desktop(launch.rs):等 `NSRunningApplication.isFinishedLaunching` + 1.5s grace(窗口到 WindowServer 的间隙),轮询间隔 25ms→250ms 指数化;cua:50ms 轮询、`is_still_launching`、单次尝试不足即超时(不重复慢尝试)。修法:open 成功后轮询 isFinishedLaunching ≤1.5s 再返回(拿不到 NSRunningApplication 就退化为现状)。

### P2 记录在案(低优先/顺车)

- 点击前 approach(x-1→x,各 10ms)+ 100ms 内落点验证(0.5pt 容差,agent-desktop mouse_move.rs)——hover 依赖型控件才需要,Vela 坐标点击是兜底路径,收益中低。
- 滚轮单事件 ≤10 行、块间 5ms(agent-desktop/cua 同款);Vela 一次 ±60 行单事件未分块。
- AX 单属性读重试壳:3 次、仅 cannotComplete、1ms 间隔(agent-desktop read_recovery)。
- 子节点分页读(AXUIElementCopyAttributeValues 128/页,agent-desktop)——万行表格不整拉;与票 D find_control 顺车。
- frame NaN 显式 isFinite 防御:Vela 现在靠「NaN 与任何数比较=false」被 `width>=2`/`intersects` 侥幸过滤,建议 LiveAXReader.frame 加显式检查(ocu:Contacts 编辑态实测给 NaN frame;一条 NaN 崩过 ocu 的 helper)。
- NSWorkspace 反诈:fresh launch 不得复用既有实例 token(agent-desktop launch.rs)——Vela open 语义宽松,低优。
- 空 AXChildren=确无子的语义(agent-desktop child_source)——Vela 不回退 AXContents 本就没这个 bug,记录防将来加回退时踩。

### Vela 已有/已侥幸防住(不用抄)

- press 前查动作名单、未广告绝不 perform(Vela ✓ 与 agent-desktop「未广告绝不 perform」同款,防 responder 假 success);
- focus 双写法(元素 kAXFocused → app FocusedUIElement)+ 读回核实(Vela ✓);
- hidSystemState 源 + cghidEventTap(Vela ✓,理由与 ocu/cua 一致:Chromium 拒收其它源);
- TextInjector 逐字素打字 + flags 清零 + down/up 同 flags 收尾(Vela ✓,EventPoster 配方);
- label 链 title→desc→placeholder(Vela ✓ desc 补位,Calculator 数字键场景成立);
- 批量读三态(value 槽 isAXValue 检查 + 类型转换,Vela 基本等价 absent/unknown);
- echo 文本(labels 全等过滤,Vela 部分防住);
- kAXErrorCannotComplete→uncertain 的 mutation 语义(Vela ✓,A-1/A-2 已成体系);
- 像素=点 1:1(F1 契约,免掉 ocu 的 scale 换算全家)。

### 明确不借(细节级新增)

后台点击全家(sky_click 事件字段/primer/focus record/WindowServer 1002 记忆)、Locked Use IPC/audit token、NSWorkspace frontmost 冻结对策(Vela 是有 runloop 的 app,不适用 daemon 坑)、bring_to_front 三重验证(前台路径,A-3 时再评)、perception 坐标换算、capture_id/PNG 契约。

### 票面影响汇总

| 新账 | 归属 |
|---|---|
| E1-E4 四件套 | **新票 E「动作正确性批」**(press 分类/双击 clickState/typeChunk flags/secure value,全部小改,全在 AXSnapshotter+CGEventPoster+AXSnapshot) |
| Chromium settle、菜单折叠、children 回退链 | 并入 B |
| open_app 就绪等待 | 并入 D |
| P2 各项 | 记录,顺车 |

执行顺序建议:**E 提到最前**(正确性 > 一切;且 E3 与 ADR-0022 统一 CGEvent 票有联动),然后按既定 A-3→B→C→D。

## 来源

- 三仓深读报告(2026-11-08,本会话三份并行代理,关键结论 file:line 已inline 在上);Vela 手线 20 项审计(同日,代理实读 Sources/)。
- **二轮细节考古(2026-11-08,§九)**:三仓 156 条微观细节三份并行代理报告 + Vela 侧 AXSnapshot.swift / AXSnapshotter.swift(LiveAXReader、AXElementHandle.press) / TextInjector/EventPoster.swift 实读核实。
- 前序:10-17 Peekaboo/OpenClaw 调研、10-21 ZCode CUA 逆向文档比对(`docs/research/voiceos-analysis.md` 相关条目与记忆)。

## 十、第三轮考古:系统真相因果图(2026-11-08,「找到原因」)

> 方法:三仓各挖「为什么」——agent-desktop 的 probe 语料(FINDINGS.md 带编号实测)、ocu 的逆向文档与实测基准、cua 的 blog(inside-macos-window-internals.md)与 issue 注释。共 67 条带出处真相;此处按**因果层次**组织,每层 = 一条系统机制 + 它解释的一簇实现细节 + 对 Vela 的意义。置信度以「实测/逆向/推断」标注。

### Layer 0:AX API 是同步 mach IPC,且 responder 会双向说谎(最深地基)

**T0.1 每个 AX 调用都是对目标进程的同步阻塞 mach 消息;目标忙则无限期悬挂——超时必须 per-element 安装(粘性属性),且读与 mutation 要用不同分片策略**(切断已发出的写无法撤销副作用,mutation 取半预算自留观察窗口)。〔实测;ad ax_ipc.rs〕Vela:全局 systemWide 1s 近似够用,但 per-call 分片是更精细的形态。

**T0.2 responder 双向违约,返回码只能证明「消息到达」,不能证明「做了/没做」**:
- 报成功没做:Finder 对 AXConfirm 返回 success 什么都不干;非 key window 的 grid 对 AXPress 回 success 不选中;`AXReplaceRangeWithText` 原生路径经 current input context——非 key 窗口时 context 为 nil,返回 success 文本不动(所以**不可用作生产写路径**);Chromium/Electron 的 AX 桥会把写「回声」出来而 renderer 从未收到(echo 假象)。
- 做了却报错:Finder 工具栏切换器执行后抛错(#3835);AXShowMenu 进 modal menu tracking 菜单已开却回 cannotComplete。
- 推论:**错误码分三类**——「可能已执行」(failure/attributeUnsupported/actionUnsupported)、「请求未到达」(cannotComplete=传输非答案、invalidUIElement、apiDisabled)、「终局缺失」(noValue/attributeUnsupported 于读取=settled absence,重试即烧 deadline)。〔全部实测,四独立来源〕Vela:票 E1 已按此修正 press 分类;「每轮重采」的设计天然是正确答案(循环即验证)。

**T0.3 AX 引用每次读都返回新指针、已释放地址会复用给别的元素——CFEqual 是框架定义的同一性;私有 remote token(20 字节, pid+tag+元素 id)才是跨进程持久地址:元素删除即死(-25202)、进程重启即死(-25204)、绝不落位到移位后的邻居;token 是地址不是 capability(未授权进程使用时每次被 TCC 以 -25211 拒)。**〔实测 M1 系列 probe〕Vela:RefAllocator 按 CFEqual/Hash 身份保号,方向正确。

**T0.4 AppKit 的状态发布是异步的:写后立即读会读到瞬态过渡(选中/焦点/值);连「属性的 count」都可以在值可读时仍应答失败(Xcode AXWindows)。**〔实测〕Vela:AXVerification 一次读回在多数场景够,轮询+稳定期(cua:200ms settle+25ms poll+250ms stability)是完整形态,归票 D 的 actionability。

**T0.5 属性边角:Xcode 空搜索框的 AXValue 返回 -25212(无值)而非空串——「空」的唯一安全证据是 AXNumberOfCharacters 成功读回 0;AXTopLevelUIElement 对菜单内容解析为 29 点高的 menu bar(不能当 AXWindow 替身做视口裁剪);AXValue 只对白名单角色读取才安全(hang 风险)。**〔实测〕Vela:批量读槽位的 isAXValue 处理 ≈ 等价;不读 AXTopLevelUIElement ✓。

### Layer 1:WindowServer 与 AX 是两本账,身份与生命周期都有缝隙

**T1.1 CG 窗口账本与 AX 窗口树独立、无事务:CG 有记录而 AX 未发布/单 ID 查询返回多条/AX 窗口桥不出 CGWindowID 三种缝隙都真实;`_AXUIElementGetWindow` 对「没有 CGWindowID 的窗口」回 illegalArgument 是终局判定,当可重试会烧光预算。**〔实测〕Vela:动作时活体判定(z 序+pid+几何)避开缓存对账,方向安全。

**T1.2 pid 会被回收;进程持久身份 = pid + proc_bsdinfo 启动时刻;NSWorkspace 对非自启进程报 launch date 零(缺失证据≠冲突证据);启动是三方竞态(WindowServer 对已退出/未注册进程都无记录,靠 libproc 裁决;文档类 app 被带到前台才开首窗;NSWorkspace open 会复用已运行实例)。**〔实测〕Vela:票 C 的进程代 token 依据在此;D+ 的 open_app 就绪等待依据也在此。

**T1.3 NSWorkspace.frontmostApplication 是「本进程 run loop 已处理的激活通知」缓存——无 run loop 的 daemon 读到的是首读快照永不更新(#5045:WhatsApp 全前台实验 0 次转换)。**〔实测〕Vela 是有 runloop 的 app,不踩此坑;但 e2e 测试编排时要知道。

**T1.4 沙盒 app 的 Open/Save 面板住在 com.apple.appkit.xpc.openAndSavePanelService 进程里——面板的窗口属主是该服务而非打开它的 app(#2237);坐标换算「没有窗口原点就没有可加的东西」,静默把窗口局部像素当屏幕坐标 = misclick 报成功。**〔实测〕Vela:PointResolver 的 topmostForeignPID 前台+属主判定与此一致。

### Layer 2:输入合成的路由、手势状态机与焦点拓扑(三仓最深的痛,大部分 Vela 可豁免)

**T2.1 Chromium 在 renderer-IPC 边界按「HID telemetry 指纹」过滤合成鼠标:普通 postToPid 的事件缺字段(subtype/clickState/窗口局部坐标戳)被静默丢弃;SLEventPostToPid 是信任通道;user-activation gate 需要一次「可信手势」,(-1,-1) 屏外 primer pair 用无窗口认领的假手势 tick 它。键盘无等价全局过滤(所以后台键盘只需 focus record)。**〔实测+Chromium 源码,cua blog 自述「耗时最长的发现」〕Vela:不做后台点击,豁免。

**T2.2 「前台」是三层独立状态:WindowServer frontmost(z 序/Space)≠ AppKit active(事件路由)≠ key window+first responder(输入落点);激活两步可分离(yabai 模式:翻内部状态不抬窗);把窗口带前台这个动作本身会重装它记住的 first responder(CUA-1767:file://… 被打成 file://g);AppKit 只为 active app 分发菜单 key equivalent。**〔实测〕Vela:前台路线下这些状态天然对齐,但「press_key 前先核实目标仍在前台」的守卫有价值(A-3 候选)。

**T2.3 事件字段语义:双击判定=mouseEventClickState 字段(票 E2 已修);macOS 26+ 合成拖拽必须共享 eventNumber+逐步 delta 字段(读 delta 不读绝对位置);「Unicode payload on key code 0」根本不是按键——\n/\t 必须发真实 Return/Tab(Chrome omnibox 实测忽略 payload 里的 \n);flags 会跨字符泄漏修饰键(Chrome 从 flags 推断,大写 E 的 Shift 泄漏到下一字符——flags 恒零,cua CDB-G04 与 Vela E3 同解);HIDSystemState 源会继承物理按住的修饰键。**〔实测〕Vela:E2/E3 已修;\n/\t 真键与拖拽字段暂不适用(无拖拽工具;TextInjector 走 AX 通道)。

**T2.4 occlusion:app 自己不知道被遮挡,只收 WindowServer 通知;Chromium 收到后停止绘制+停止 AX 树更新(「其它 Space 拿不到树」的根因是 occlusion 不是 Space);AX observer 必须用私有 _AXObserverAddNotificationAndCheckRemote 才会被 Blink 当「remote-aware」而不冻结树;SLSHWCaptureWindowList 直读 GPU backing store 可截被遮挡/异 Space 窗口(SCK 对后者 -3811,HW 15-45ms vs SCK 87-155ms)。**〔实测+Chromium 源码〕Vela:前台路线豁免;若未来做窗口级截图,HW capture 是正解。

**T2.5 Chromium AX 两阶段惰性物化:flip AXManualAccessibility 立即返回,树异步长出(原生 app 拒绝该属性零代价)——set 成功≠树就绪,必须轮询 ready(2-4s 窗口)。**〔实测,CUA-1766/#1616〕Vela:票 B+ 的 causal 依据。

**T2.6 时序常量全部实测校准且跨版本漂移:sky recipe 零间隔在 macOS 26 丢键(18/20)各加 10ms 全过而 27 全过;scale=0 时 30 轮全败且毒化后续按键循环;跨通道(SkyLight record vs CGEvent)无顺序保证必须留缝。**〔实测矩阵〕Vela 的配方常量(ADR-0007)同样是实测锚定,纪律一致。

### Layer 3:平台硬约束(不可绕过,只能结构化拒绝)

- 合成右键被 Chromium 在非 HID 路径胁迫成左键;游戏引擎(Blender GHOST/Unity)只认 cghidEventTap+mouseMoved 前导;无图形会话的进程碰 NSApplication 直接 SIGABRT(先问 SessionGetInfo)。〔实测〕
- 「宁可结构化拒绝,不可貌似成功」是三仓共同的元规律(cua window_scope 结构性不变量;ad Read Outcomes;Vela 的 PressOutcome/effect 词表同宗)。

### 对 Vela 的定位结论

三仓最深的痛(SkyLight 逆向、synthetic focus、occlusion keep-alive、后台键盘)全部服务于「后台/无人值守」场景——**Vela 的产品形态(用户在场、前台操作、AX 优先)天然豁免 Layer 2 深水区**。Vela 必须吃透的是 Layer 0(AX IPC 纪律与 responder 违约——A/E 票已吃下大半)和 Layer 1 浅层(pid 回收→票 C;启动竞态→D+;属主判定→已有)。这张图同时验证:Vela 的「每轮重采+效果词表」架构选择,恰是 Layer 0 真相(T0.2 responder 双向违约、投递由观察判定)的正面答案。
