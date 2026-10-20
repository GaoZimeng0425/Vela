# 22: 屏幕观察不得读 Vela 自身进程(设置窗口在前台时 Agent 必崩)

**What to build:** 屏幕观察(`AXSnapshotter` / `ScreenCaptureKitCapturer` / 门控与注入用的 `frontmostBundleID`)在「前台应用就是 Vela 自己」时不再对自身进程发 AX 读,而是退回最近一个非 Vela 的前台应用;并在所有 `AXUIElementCreateApplication(pid)` 入口加一道 pid ≠ 自身 的硬护栏,护栏独立于前台应用怎么选。

**Blocked by:** None (can start immediately)

**Status:** resolved

- [x] 硬护栏:`AXSnapshotter.capture()`、`focusedSelectedText()`、元素 `focus()` 等凡以 pid 建 AX 应用元素处,`pid == ProcessInfo.processInfo.processIdentifier` 一律短路(空快照 / 空串 / false),绝不向自身进程发 AX 请求。`ScreenCaptureKitCapturer.capture()` 读焦点窗口标题处同样跳过自身
- [x] 有效前台应用:新增 MainActor 的前台跟踪(订阅 `NSWorkspace.didActivateApplicationNotification`,记住最近一个 pid ≠ 自身 的 `NSRunningApplication`);`AXSnapshotter`、`ScreenCaptureKitCapturer`、`AppEnvironment` 里 `frontmostBundleID` 闭包统一改从它取,前台是自己时用它回退,没有可回退的按「无前台应用」处理
- [x] 可测:`AXSnapshotter` 的前台来源从写死的 `NSWorkspace.shared.frontmostApplication` 改为可注入闭包(默认仍是 NSWorkspace);单测:注入自身 pid → 返回空快照且 `AXTreeReading` 零调用;注入他人 pid → 照常走 reader
- [x] 真机:打开设置窗口(保持为 key window),按住 Agent 热键说一句、松开:不崩,观察到的是设置窗口之前的那个应用;`VELA_DEBUG_EVENTS=1` 日志里看得到观察目标
- [x] 全量测试连跑 3 轮全绿(320 tests / 46 suites,三轮零失败)
- [ ] 可选:设置窗口是否应在 Agent 会话开始时主动让路(orderOut / resignKey),这是产品决定,做之前问用户;「有效前台应用」若成为跨模块概念,走 domain-modeling 进 CONTEXT.md

## Comments

2026-10-20 真机验收(工单 01)发现,崩溃报告 `~/Library/Logs/DiagnosticReports/Vela-2026-10-20-184246.ips`,`EXC_BREAKPOINT (SIGTRAP)`,崩在 `com.apple.root.user-initiated-qos.cooperative` 线程。

复现:在设置窗口里录完热键、窗口仍是前台 → 按住 Agent 热键说话 → 松开 → 必崩。日志末行 `[vela-agent] [步1] 思考`,崩在第一步的屏幕观察。

根因(栈底到栈顶):`SessionCoordinator.begin → AgentFlow.run → AgentLoop.run → ScreenSensor.observe → AXSnapshotter.capture → SnapshotBuilder.build → LiveAXReader.read → AXUIElementCopyMultipleAttributeValues`。此时 `NSWorkspace.frontmostApplication` 是 Vela 自己(设置窗口为 key),AX 客户端 API 对**本进程**的元素不走 mach IPC,AppKit 在**调用线程上进程内直接应答**:`NSHostingView.accessibilityChildren → ViewRendererHost.updateViewGraph → … → HotkeySettingsPage.thresholdSlider` 的 `Binding.get` 闭包。该闭包在 View 上下文形成、被推断为 MainActor 隔离,运行期的 `swift_task_checkIsolated → dispatch_assert_queue` 发现当前不在主队列 → trap。主线程同时卡在 `NSHostingView.requestUpdate` 等 SwiftUI 更新锁。

所以不是哪处代码在后台线程写了 `@Published`(`AppEnvironment` / `StatusPanelController` 都是 `@MainActor`,编译期就排除了),而是「对自己进程做 AX 读」这个动作本身把 SwiftUI 拖到了后台线程。任何 Vela 自己的窗口(设置窗口;将来 M3 的覆盖窗若可成为 key)处于前台时都会触发,与设置页具体控件无关。

修法分两层:护栏保证永不崩(即便前台选择逻辑以后再改);有效前台应用保证 Agent 看的是用户真正想操作的那个应用。

2026-10-20 实现(代码完工,待真机验收):
- 新增 `Sources/ScreenContext/FrontmostTracker.swift`:`FrontmostApp`(值快照,`isSelf`)、`ForeignFrontmostStore`(锁存最近非自身激活应用;不跟踪退出,陈旧 pid 由 AX 优雅失败兜底,已注注释)、`FrontmostTracker`(@MainActor 订阅 `didActivateApplicationNotification`,种子取启动时前台;与 App 同生命周期不注销,由 `AppEnvironment.frontmostTracker` 持有——闭包只强引用 store,不持 tracker 本体)。
- 护栏落地 4 处 `AXUIElementCreateApplication` 入口:`AXSnapshotter.capture`(自身/无前台 → 空快照并清 ref 表)、`focusedSelectedText`(转实例方法,唯一调用方 AppEnvironment 已同步)、`AXElementHandle.focus`、`ScreenCaptureKitCapturer.capture` 标题读取。前台来源统一 `frontmost: (@Sendable () -> FrontmostApp?)?` 注入,默认 `FrontmostApp.liveSource`(直读 NSWorkspace,历史行为)。
- 门控 `frontmostBundleID` 改走有效前台;无回退时 `""`,经查 `Gate.verdict` 的 `map(contains)` 使 `""` 与 nil 等价(不匹配任何 bundle 规则),安全。
- 观察目标日志:`ScreenSensor.observe` 增 `[vela-sensor] 观察 应用=… 元素=…`(`VELA_DEBUG_EVENTS=1`),真机验收直接可核。
- 测试:`Tests/ScreenContextTests/FrontmostTests.swift` 6 例——store 语义(自身不记/回退/种子)、capture 自身 pid 零 AX 读、无前台、focusSelectedText 自身零读、他应用身份透传(真窗口路径由 SnapshotBuilderTests + 真机覆盖,reader 经 `NodeRead` 闭包注入计数)。
- 评审(双轴)后收敛:护栏判断收进 `FrontmostApp.isSelf`(原 5 处内联)、默认闭包提 `liveSource`(原两处逐字重复)、`NodeRead` 降 internal(测试 @testable 可见)。
- 范围外记录:`TextInjector.captureTarget` 的注入目标仍直读前台(听写热键按下时前台是 Vela 自己的场景未处理),属注入目标概念,不在本票;如需要另立。

2026-10-20 真机验证通过:装 `e5cf774` 构建(19:33 打包),设置窗口保持前台按住 Agent 热键说话、松开——不崩,会话正常走完。工单关闭。
