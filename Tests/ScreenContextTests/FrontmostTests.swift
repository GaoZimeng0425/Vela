import ApplicationServices
import Foundation
import Testing
import AgentCore
@testable import ScreenContext

/// 工单 22:有效前台应用——排除 Vela 自身,自身前台时回退到最近激活的他应用。
@Suite("有效前台应用", .timeLimit(.minutes(1)))
struct FrontmostTests {
    @Test("自身激活不记;他应用激活记住;其后自身再前台仍回退到他应用")
    func storeSemantics() {
        let own = ProcessInfo.processInfo.processIdentifier
        let store = ForeignFrontmostStore(ownPID: own)
        #expect(store.effective() == nil)

        store.noteActivation(FrontmostApp(pid: own, localizedName: "Vela", bundleID: "com.gaozimeng.vela"))
        #expect(store.effective() == nil)  // 自身不算有效前台

        let safari = FrontmostApp(pid: own + 1, localizedName: "Safari", bundleID: "com.apple.Safari")
        store.noteActivation(safari)
        #expect(store.effective() == safari)

        store.noteActivation(FrontmostApp(pid: own, localizedName: "Vela", bundleID: "com.gaozimeng.vela"))
        #expect(store.effective() == safari)  // 自身前台:回退到 Safari
    }

    @Test("种子:启动即前台为自身 → 无有效前台;种子为他应用 → 直接生效")
    func seed() {
        let own = ProcessInfo.processInfo.processIdentifier
        #expect(ForeignFrontmostStore(ownPID: own, seed: FrontmostApp(pid: own)).effective() == nil)
        let notes = FrontmostApp(pid: own - 1, localizedName: "备忘录", bundleID: "com.apple.Notes")
        #expect(ForeignFrontmostStore(ownPID: own, seed: notes).effective() == notes)
    }
}

/// 工单 22 护栏:凡以 pid 建 AX 应用元素,自身 pid 一律短路——对自身进程做 AX 读会被
/// AppKit 在调用线程上进程内应答(真机崩在设置页 Binding 的 MainActor 断言)。
@Suite("AX 自身进程护栏", .timeLimit(.minutes(1)))
struct SelfProcessGuardTests {
    /// 计数 reader:护栏生效时一次都不该被调到。
    final class CountingReader: AXTreeReading, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var count = 0
        func read(_ node: AXUIElement) -> (info: AXNodeInfo, children: [AXUIElement]) {
            lock.withLock { count += 1 }
            return (AXNodeInfo(role: ""), [])
        }
    }

    private static let own = ProcessInfo.processInfo.processIdentifier
    private static func ownApp() -> FrontmostApp {
        FrontmostApp(pid: own, localizedName: "Vela", bundleID: "com.gaozimeng.vela")
    }

    @Test("前台是自身:capture 返回无有效前台空快照,零 AX 读,ref 表为空")
    func captureSkipsSelf() async {
        let reader = CountingReader()
        let snapshotter = AXSnapshotter(frontmost: Self.ownApp, reader: reader.read)
        let snap = await snapshotter.capture()
        #expect(snap.appName == "(无有效前台应用)")
        #expect(snap.elements.isEmpty)
        #expect(reader.count == 0)
        #expect(snapshotter.element(for: "e1") == nil)
    }

    /// 只认 alive 里的进程活着(名字从表里取)
    private static func target(recent: FrontmostApp?, alive: [pid_t: String]) -> ActionTarget {
        ActionTarget(recent: { recent }, running: { pid in alive[pid].map { FrontmostApp(pid: pid, localizedName: $0) } })
    }

    private static func withTask<R>(_ pid: pid_t, _ name: String, _ body: () async -> R) async -> R {
        let task = TaskTarget()
        task.note(pid: pid, name: name)
        return await TaskTarget.$current.withValue(task) { await body() }
    }

    @Test("任务目标已退出 → 空快照、不带 pid、提示 open_app,零 AX 读")
    func captureExitedTarget() async {
        let reader = CountingReader()
        let slack = FrontmostApp(pid: 66, localizedName: "Slack")
        let snapshotter = AXSnapshotter(frontmost: { slack }, reader: reader.read,
                                        target: Self.target(recent: slack, alive: [66: "Slack"]))
        let snap = await Self.withTask(4242, "备忘录") { await snapshotter.capture() }
        #expect(snap.appName == "(这件任务的目标应用「备忘录」已退出——用 open_app 重新打开要操作的应用)")
        #expect(snap.pid == nil)
        #expect(snap.elements.isEmpty)
        #expect(reader.count == 0)
    }

    @Test("任务目标是自身 → 照旧不向自身发 AX")
    func captureTargetSelfSkipped() async {
        let reader = CountingReader()
        let snapshotter = AXSnapshotter(frontmost: { nil }, reader: reader.read,
                                        target: Self.target(recent: nil, alive: [Self.own: "Vela"]))  // 自身 pid 查得到自身
        let snap = await Self.withTask(Self.own, "Vela") { await snapshotter.capture() }
        #expect(snap.appName == "(无有效前台应用)")
        #expect(snap.pid == nil)
        #expect(reader.count == 0)
        #expect(snapshotter.element(for: "e1") == nil)
    }

    @Test("有任务目标、最近在前台的是 Slack:观察看的是目标")
    func captureFollowsTaskTarget() async {
        let slack = FrontmostApp(pid: 66, localizedName: "Slack")
        let snapshotter = AXSnapshotter(frontmost: { slack }, reader: CountingReader().read,
                                        chromiumPrimer: { _ in false },  // 不对真进程设 AX 开关
                                        target: Self.target(recent: slack, alive: [66: "Slack", 999_999: "备忘录"]))
        let snap = await Self.withTask(999_999, "备忘录") { await snapshotter.capture() }
        #expect(snap.appName == "备忘录")
        #expect(snap.pid == 999_999)
    }

    /// 记下 find_control 去哪个进程找焦点窗口(返回 nil:不发真 AX)
    final class WindowProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var pids: [pid_t] = []
        func window(_ pid: pid_t) -> AXUIElement? { lock.withLock { pids.append(pid) }; return nil }
        var asked: [pid_t] { lock.withLock { pids } }
    }

    @Test("find_control:有任务目标时搜目标,不搜最近在前台的 Slack;没有任务目标才搜 Slack")
    func findControlsSearchesTaskTarget() async {
        let probe = WindowProbe()
        let slack = FrontmostApp(pid: 66, localizedName: "Slack")
        let snapshotter = AXSnapshotter(frontmost: { slack }, reader: CountingReader().read,
                                        target: Self.target(recent: slack, alive: [66: "Slack", 55: "备忘录"]),
                                        focusedWindow: { probe.window($0) })
        let found = await Self.withTask(55, "备忘录") { snapshotter.findControls(matching: "发送") }
        #expect(found.elements.isEmpty)
        #expect(probe.asked == [55])
        _ = snapshotter.findControls(matching: "发送")
        #expect(probe.asked == [55, 66])
    }

    @Test("无前台:沿用「(未知)」空快照,零 AX 读")
    func captureNoFrontmost() async {
        let reader = CountingReader()
        let snap = await AXSnapshotter(frontmost: { nil }, reader: reader.read).capture()
        #expect(snap.appName == "(未知)")
        #expect(reader.count == 0)
    }

    @Test("前台是自身:focusSelectedText 返回空,零 AX 读")
    func selectedTextSkipsSelf() {
        let reader = CountingReader()
        let text = AXSnapshotter(frontmost: Self.ownApp, reader: reader.read).focusedSelectedText()
        #expect(text.isEmpty)
        #expect(reader.count == 0)
    }

    @Test("前台为他应用:身份如实透传,AX 读失败优雅降级为仅应用名(真窗口路径由 SnapshotBuilderTests 与真机覆盖)")
    func captureForeignPropagates() async {
        let reader = CountingReader()
        // 不存在的 pid:copyElement 失败 → 仅应用名快照,不崩、无残留 ref
        let foreign = FrontmostApp(pid: 999_999, localizedName: "幽灵应用", bundleID: "ghost.app")
        let snap = await AXSnapshotter(frontmost: { foreign }, reader: reader.read).capture()
        #expect(snap.appName == "幽灵应用")
        #expect(snap.bundleID == "ghost.app")
        #expect(snap.elements.isEmpty)
    }
}
