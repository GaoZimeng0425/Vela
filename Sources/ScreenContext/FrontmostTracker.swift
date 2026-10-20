import AppKit
import Foundation

/// 有效前台应用候选(值快照;`NSRunningApplication` 不可跨线程携带)。
public struct FrontmostApp: Sendable, Equatable {
    public let pid: pid_t
    public let localizedName: String?
    public let bundleID: String?

    public init(pid: pid_t, localizedName: String? = nil, bundleID: String? = nil) {
        self.pid = pid
        self.localizedName = localizedName
        self.bundleID = bundleID
    }

    init(_ app: NSRunningApplication) {
        self.init(pid: app.processIdentifier, localizedName: app.localizedName, bundleID: app.bundleIdentifier)
    }

    /// 是否 Vela 自身进程(工单 22 护栏:对自身做 AX 读会被 AppKit 进程内在调用线程应答)
    var isSelf: Bool { Self.isSelf(pid) }
    static func isSelf(_ pid: pid_t) -> Bool { pid == ownPID }
    private static let ownPID = ProcessInfo.processInfo.processIdentifier

    /// 默认前台来源:直读 NSWorkspace(注入 FrontmostTracker 才有「排除自身 + 回退」)
    static let liveSource: @Sendable () -> FrontmostApp? = {
        NSWorkspace.shared.frontmostApplication.map(FrontmostApp.init)
    }
}

/// 最近一个非自身前台应用的存储:MainActor 观察者写、任意线程读(工单 22)。
/// 不跟踪应用退出:有效前台可能是已退出的陈旧 pid——AX 读会优雅失败返回空快照,
/// 门控 bundleID 会短暂失真到下一次激活事件,均可接受。
/// 自身的激活不记——对自身进程做 AX 读会被 AppKit 在调用线程上进程内应答(曾把
/// SwiftUI 拖下主线程触发隔离断言崩溃);前台是 Vela 自己(如设置窗口)时,
/// 观察 / 门控 / 截图标题都应回退到这里存的那个应用。
final class ForeignFrontmostStore: @unchecked Sendable {
    private let lock = NSLock()
    private var foreign: FrontmostApp?
    private let ownPID: pid_t

    init(ownPID: pid_t = ProcessInfo.processInfo.processIdentifier, seed: FrontmostApp? = nil) {
        self.ownPID = ownPID
        if let seed, seed.pid != ownPID { foreign = seed }
    }

    /// 激活事件进来:他应用就记住。返回更新后的有效前台。
    @discardableResult
    func noteActivation(_ app: FrontmostApp?) -> FrontmostApp? {
        guard let app, app.pid != ownPID else { return effective() }
        return lock.withLock {
            foreign = app
            return app
        }
    }

    func effective() -> FrontmostApp? { lock.withLock { foreign } }
}

/// 有效前台应用跟踪:订阅 NSWorkspace 激活通知,排除 Vela 自身。
/// 与 App 同生命周期(装在 AppEnvironment 上),观察者不注销。
@MainActor
public final class FrontmostTracker {
    private let store: ForeignFrontmostStore

    public init() {
        // 种子只在他应用时生效;nil = 启动时无前台或前台就是自己
        store = ForeignFrontmostStore(seed: NSWorkspace.shared.frontmostApplication.map(FrontmostApp.init))
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [store] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            store.noteActivation(app.map(FrontmostApp.init))
        }
    }

    /// 给 AXSnapshotter / ScreenCaptureKitCapturer / 门控用的前台来源(任意线程、Sendable 闭包可取)。
    public nonisolated var effectiveFrontmost: @Sendable () -> FrontmostApp? { { [store] in store.effective() } }
}
