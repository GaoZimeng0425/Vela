import AppKit
import CoreGraphics
import Foundation
import AgentCore
import ScreenContext

/// 发往前台的动作之前,确保前台是要操作的应用、而不是 Vela 自己。
///
/// 对话窗口打字发送后留在前面(ADR-0021 第 4 条 2026-12-14 改正:不再发送即交还焦点)。
/// 按键、打字、坐标点击、滚动、跑脚本 / 快捷指令都作用在前台或屏幕最上层:前台是 Vela 时
/// 会落进对话窗口自己。所以这些动作执行前先把目标应用切到前台、等它真到前台(有上限)再动手;
/// 切不过去就让这一步失败并说明原因,不打进对话窗口。
///
/// 目标 = 元素属主(带 ref 的动作);否则这件任务记下的应用(`TaskTarget`:open_app 打开的,或对话窗口不在前时
/// 观察到的前台应用);没记过(或不看屏幕的任务)才用 Vela 以外最近在前台的应用(FrontmostTracker 记的)。
/// 前台本来就不是 Vela(语音路径、open_app 之后)时什么都不做,不重复激活。
public struct ForegroundGuard: Sendable {
    /// 切前台等对方到前台的上限(激活等待统一用它)
    public static let activationTimeout: Duration = .milliseconds(500)
    /// 用户最近这么久内按过键就算还在打字:先等静止再切走
    public static let typingQuietInterval: TimeInterval = 1
    /// 等用户停手的上限;过了还在打字,这一步失败
    public static let typingWaitLimit: Duration = .seconds(5)

    private let selfIsFrontmost: @Sendable () async -> Bool
    private let target: @Sendable () -> FrontmostApp?
    private let activate: @Sendable (pid_t) async -> Bool
    private let awaitQuietKeyboard: @Sendable () async -> Bool
    private let pointerOverForeignApp: @Sendable () -> Bool

    /// - selfIsFrontmost: 此刻前台是不是 Vela 自己
    /// - target: Vela 以外最近在前台的应用(取不到 = nil)
    /// - activate: 把 pid 切到前台并等它真到前台;到点没到返回 false
    /// - awaitQuietKeyboard: 等用户停止打字(有上限);到上限还在打返回 false
    /// - pointerOverForeignApp: 鼠标下最上层是不是别的应用的窗口(Vela 自己的窗口盖着 = false)
    public init(
        selfIsFrontmost: @escaping @Sendable () async -> Bool,
        target: @escaping @Sendable () -> FrontmostApp?,
        activate: @escaping @Sendable (pid_t) async -> Bool,
        awaitQuietKeyboard: @escaping @Sendable () async -> Bool = { true },
        pointerOverForeignApp: @escaping @Sendable () -> Bool = { true }
    ) {
        self.selfIsFrontmost = selfIsFrontmost
        self.target = target
        self.activate = activate
        self.awaitQuietKeyboard = awaitQuietKeyboard
        self.pointerOverForeignApp = pointerOverForeignApp
    }

    /// 不做切换(测试与不在 Vela 进程里跑的装配:前台永远当作不是 Vela)
    public static let inactive = ForegroundGuard(selfIsFrontmost: { false }, target: { nil }, activate: { _ in true })

    /// 动作前调用(参数与权限都检查过之后):nil = 可以动手;非 nil = 这一步不执行,原样作为工具结果返回。
    /// `owner`:动作对象的属主进程(带 ref 时已知),优先于最近前台应用。
    public func prepare(owner: pid_t? = nil) async -> ToolResult? {
        guard await selfIsFrontmost() else { return nil }
        let recent = target()
        let pid: pid_t
        if let owner {
            pid = owner  // 元素属主:出自这件任务自己的观察
        } else if let task = TaskTarget.current?.app {
            // 这件任务的目标:对话窗口在前时观察也只看它(ScreenSensor),动作切到它,两者对同一个应用。
            // 用户中途点到别的应用不改目标;改目标只靠 open_app
            pid = task.pid
        } else if let recent {
            pid = recent.pid  // 还没观察过,或不看屏幕的任务(rewrite 等)
        } else {
            return ToolResult(effect: .rejected,
                              detail: "前台是 Vela 的对话窗口,不知道要操作哪个应用,这一步没有执行——先用 open_app 打开要操作的应用")
        }
        // 用户正在对话窗口里打字:切走会把后半句打进别的应用。等停手(有上限),不加确认
        guard await awaitQuietKeyboard() else {
            return ToolResult(effect: .rejected,
                              detail: "你还在对话窗口里打字,没有切走,这一步没有执行——停手后再试")
        }
        guard await activate(pid) else {
            let name = TaskTarget.current?.app.flatMap { $0.pid == pid ? $0.name : nil }
                ?? (recent?.pid == pid ? recent?.localizedName : nil)
            return ToolResult(effect: .rejected,
                              detail: "没能把「\(name ?? "要操作的应用")」切到前台(前台仍是 Vela 的对话窗口),这一步没有执行——可以先用 open_app 打开它再试")
        }
        return nil
    }

    /// 不指定位置的滚动滚的是鼠标下的区域:鼠标下是 Vela 自己的窗口就不滚(切前台挪不走鼠标)
    public func refuseIfPointerOverSelf() -> ToolResult? {
        guard !pointerOverForeignApp() else { return nil }
        return ToolResult(effect: .rejected,
                          detail: "鼠标下是 Vela 自己的窗口(或没有别的应用的窗口),这一步没有执行——传 ref 或坐标 x/y 指定在哪里滚")
    }
}

extension ForegroundGuard {
    /// 真机装配:前台读 NSWorkspace,目标取 FrontmostTracker 的 effectiveFrontmost。
    public static func live(target: @escaping @Sendable () -> FrontmostApp?) -> ForegroundGuard {
        ForegroundGuard(
            selfIsFrontmost: {
                await MainActor.run {
                    NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
                }
            },
            target: target,
            activate: { pid in await ActivationWaiter.activate(pid: pid, timeout: activationTimeout) },
            awaitQuietKeyboard: { await awaitQuietKeyboard(limit: typingWaitLimit) },
            pointerOverForeignApp: {
                guard let location = CGEvent(source: nil)?.location else { return true }  // 读不到鼠标位置:不拦
                return CoordinateOwnership.ownerPID(at: location) != nil
            })
    }

    /// 距最近一次按键不足静止间隔就睡到够为止,直到上限。
    /// 降级(fail-open):没有「输入监控」权限时按键时间读不准,不等、直接放行切前台——
    /// 宁可偶尔打断用户打字,也不让每一步都卡满上限再失败
    static func awaitQuietKeyboard(limit: Duration) async -> Bool {
        guard listenEventAccess else { return true }
        let deadline = ContinuousClock.now + limit
        while true {
            let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
            if idle >= typingQuietInterval { return true }
            let wait = Duration.milliseconds(Int((typingQuietInterval - idle) * 1000) + 10)
            guard ContinuousClock.now + wait <= deadline else { return false }
            try? await Task.sleep(for: wait)
            if Task.isCancelled { return false }
        }
    }
}

extension ForegroundGuard {
    /// 输入监控权限自检:进程内只查一次,结果记进标准错误(真机排查「打字中为什么没等」用)
    static let listenEventAccess: Bool = {
        let granted = CGPreflightListenEventAccess()
        FileHandle.standardError.write(Data("[vela-tools] 输入监控权限:\(granted ? "有" : "无,打字静止检测降级为不等")\n".utf8))
        return granted
    }()
}

/// 协作式激活 + 等激活通知(上限内):Vela 在前台,先让出再请对方激活(只调 activate 系统可能不批准)。
/// 到了前台再给一次 runloop,让对方窗口来得及成为 key、接得住随后的按键。
@MainActor
final class ActivationWaiter {
    private var continuation: CheckedContinuation<Bool, Never>?
    private var observer: NSObjectProtocol?
    private var timer: Task<Void, Never>?

    static func activate(pid: pid_t, timeout: Duration) async -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return false }
        let arrived = await ActivationWaiter().wait(for: app, timeout: timeout)
        if arrived {
            await withCheckedContinuation { (turn: CheckedContinuation<Void, Never>) in
                RunLoop.main.perform { turn.resume() }
            }
        }
        return arrived
    }

    private func wait(for app: NSRunningApplication, timeout: Duration) async -> Bool {
        let pid = app.processIdentifier
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            observer = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
            ) { [weak self] note in
                let activated = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard activated?.processIdentifier == pid else { return }
                MainActor.assumeIsolated { self?.finish(true) }
            }
            timer = Task { @MainActor [weak self] in
                try? await Task.sleep(for: timeout)
                self?.finish(NSWorkspace.shared.frontmostApplication?.processIdentifier == pid)
            }
            NSApp.yieldActivation(to: app)
            app.activate()
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { finish(true) }
        }
    }

    private func finish(_ arrived: Bool) {
        guard let continuation else { return }
        self.continuation = nil
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observer = nil
        timer?.cancel()
        continuation.resume(returning: arrived)
    }
}
