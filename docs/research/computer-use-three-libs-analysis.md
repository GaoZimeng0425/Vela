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

## 来源

- 三仓深读报告(2026-11-08,本会话三份并行代理,关键结论 file:line 已inline 在上);Vela 手线 20 项审计(同日,代理实读 Sources/)。
- 前序:10-17 Peekaboo/OpenClaw 调研、10-21 ZCode CUA 逆向文档比对(`docs/research/voiceos-analysis.md` 相关条目与记忆)。
