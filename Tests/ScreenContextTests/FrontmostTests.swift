import ApplicationServices
import Foundation
import Testing
@testable import ScreenContext

/// 工单 22:有效前台应用——排除 Vela 自身,自身前台时回退到最近激活的他应用。
@Suite("有效前台应用")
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
@Suite("AX 自身进程护栏")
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

    @Test("看指定目标应用:目标已退出 → 空快照、不带 pid、提示 open_app,零 AX 读")
    func captureExitedTarget() async {
        let reader = CountingReader()
        let snapshotter = AXSnapshotter(frontmost: { nil }, reader: reader.read, runningApp: { _ in nil })
        let snap = await snapshotter.capture(pid: 4242, name: "备忘录")
        #expect(snap.appName == "(这件任务的目标应用「备忘录」已退出——用 open_app 重新打开要操作的应用)")
        #expect(snap.pid == nil)
        #expect(snap.elements.isEmpty)
        #expect(reader.count == 0)
    }

    @Test("看指定目标应用:目标是自身 → 照旧不向自身发 AX")
    func captureTargetSelfSkipped() async {
        let reader = CountingReader()
        let own = ProcessInfo.processInfo.processIdentifier
        let snapshotter = AXSnapshotter(frontmost: { nil }, reader: reader.read,
                                        runningApp: { $0 == own ? Self.ownApp() : nil })  // 自身 pid 查得到自身
        let snap = await snapshotter.capture(pid: own, name: "Vela")
        #expect(snap.appName == "(无有效前台应用)")
        #expect(snap.pid == nil)
        #expect(reader.count == 0)
        #expect(snapshotter.element(for: "e1") == nil)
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
