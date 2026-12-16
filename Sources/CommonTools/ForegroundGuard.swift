import AppKit
import CoreGraphics
import Foundation
import AgentCore
import ScreenContext

/// 发往前台的动作之前,确保前台是这件任务要操作的应用。
///
/// 对话窗口打字发送后留在前面(ADR-0021 第 4 条 2026-12-14 改正:不再发送即交还焦点)。
/// 按键、打字、坐标点击、滚动、跑会动界面的脚本 / 快捷指令都作用在前台或屏幕最上层:前台不是要操作的应用时
/// 会落进对话窗口或用户自己切去的应用。所以这些动作执行前先等用户停手、把动作目标切到前台、等它真到前台
/// (有上限)再动手;切不过去就让这一步失败并说明原因。
///
/// 要操作的应用由 `ActionTarget` 统一解析(元素属主 → 这件任务的目标 → Vela 以外最近在前台的应用);
/// 在工具调用里直接读 `LandingExecutor` 这次算好的落点应用(`ActionTarget.landing`),与确认门控同一个结果。
/// 前台已经是它就什么都不做,不重复激活。
public struct ForegroundGuard: Sendable {
    /// 切前台等对方到前台的上限(激活等待统一用它)
    public static let activationTimeout: Duration = .milliseconds(500)
    /// 用户最近这么久内按过键、点过、拖过或滚过就算还在操作:先等静止再切走
    public static let inputQuietInterval: TimeInterval = 1
    /// 等用户停手的上限;过了还在操作,这一步失败
    public static let inputWaitLimit: Duration = .seconds(5)

    private let enabled: Bool
    private let frontmostPID: @Sendable () async -> pid_t?
    private let target: ActionTarget
    private let activate: @Sendable (pid_t) async -> Bool
    private let awaitIdleInput: @Sendable () async -> Bool
    private let pointerOwnerPID: @Sendable () -> pid_t?

    /// - frontmostPID: 此刻系统前台的进程(取不到 = nil)
    /// - target: 动作目标的统一解析
    /// - activate: 把 pid 切到前台并等它真到前台;到点没到返回 false
    /// - awaitIdleInput: 等用户停止操作键盘鼠标(有上限);到上限还在操作返回 false
    /// - pointerOwnerPID: 鼠标下最上层窗口的属主(Vela 自己的窗口盖着或没有窗口 = nil)
    public init(
        frontmostPID: @escaping @Sendable () async -> pid_t?,
        target: ActionTarget,
        activate: @escaping @Sendable (pid_t) async -> Bool,
        awaitIdleInput: @escaping @Sendable () async -> Bool = { true },
        pointerOwnerPID: @escaping @Sendable () -> pid_t?
    ) {
        self.init(enabled: true, frontmostPID: frontmostPID, target: target, activate: activate,
                  awaitIdleInput: awaitIdleInput, pointerOwnerPID: pointerOwnerPID)
    }

    private init(enabled: Bool, frontmostPID: @escaping @Sendable () async -> pid_t?, target: ActionTarget,
                 activate: @escaping @Sendable (pid_t) async -> Bool,
                 awaitIdleInput: @escaping @Sendable () async -> Bool,
                 pointerOwnerPID: @escaping @Sendable () -> pid_t?) {
        self.enabled = enabled
        self.frontmostPID = frontmostPID
        self.target = target
        self.activate = activate
        self.awaitIdleInput = awaitIdleInput
        self.pointerOwnerPID = pointerOwnerPID
    }

    /// 不做切换(测试与不在 Vela 进程里跑的装配)
    public static let inactive = ForegroundGuard(
        enabled: false, frontmostPID: { nil }, target: ActionTarget(recent: { nil }), activate: { _ in true },
        awaitIdleInput: { true }, pointerOwnerPID: { nil })

    /// 这一步落在哪个应用:调用里读 LandingExecutor 算好的(与门控同一个),链外(直接调工具)才现算
    private func landing(owner: pid_t?) -> ActionTarget.Resolution {
        ActionTarget.landing ?? target.resolve(owner: owner)
    }

    /// 动作前调用(参数与权限都检查过之后):nil = 可以动手;非 nil = 这一步不执行,原样作为工具结果返回。
    /// 拒绝一律是 `refused`(执行前被拦,动作没有执行):循环按它数「连着被拦」的步数
    /// `owner`:动作对象的属主进程(带 ref 时已知),优先于这件任务的目标。
    public func prepare(owner: pid_t? = nil) async -> ToolResult? {
        guard enabled else { return nil }
        let front = await frontmostPID()
        let app: FrontmostApp
        switch landing(owner: owner) {
        case .app(let resolved):
            app = resolved
        case .exited(let name):
            return ToolResult(effect: .refused,
                              detail: "要操作的「\(name ?? "应用")」已经退出,这一步没有执行——先用 open_app 重新打开它")
        case .none:
            // 没有任务目标、也没有最近在前台的别的应用:前台不是 Vela 就照旧作用于前台
            guard front == Self.ownPID else { return nil }
            return ToolResult(effect: .refused,
                              detail: "前台是 Vela 的对话窗口,不知道要操作哪个应用,这一步没有执行——先用 open_app 打开要操作的应用")
        }
        guard front != app.pid else { return nil }
        let name = app.localizedName ?? "要操作的应用"
        // 用户正在操作(对话窗口或自己切去的应用里打字、点、拖、滚):切走会打断他。等停手(有上限),不加确认
        guard await awaitIdleInput() else {
            return ToolResult(effect: .refused,
                              detail: "你还在操作,没有切到「\(name)」,这一步没有执行——停手后再试")
        }
        guard await activate(app.pid) else {
            return ToolResult(effect: .refused,
                              detail: "没能把「\(name)」切到前台,这一步没有执行——可以先用 open_app 打开它再试")
        }
        return nil
    }

    private static let ownPID = ProcessInfo.processInfo.processIdentifier

    /// 不指定位置的滚动滚的是鼠标下的区域:鼠标下的窗口不属于这一步的落点应用就不滚
    /// (Vela 自己的窗口、用户切去的别的应用都算;切前台挪不走鼠标)
    public func refuseIfPointerNotOverTarget() -> ToolResult? {
        guard enabled else { return nil }
        let owner = pointerOwnerPID()
        switch landing(owner: nil) {
        case .app(let app) where owner == app.pid: return nil
        case .none where owner != nil: return nil  // 没有可认的目标:鼠标下是别的应用就照旧滚
        default: break
        }
        return ToolResult(effect: .refused,
                          detail: "鼠标下不是要操作的应用的窗口,这一步没有执行——传 ref 或坐标 x/y 指定在哪里滚")
    }
}

extension ForegroundGuard {
    /// 真机装配:前台读 NSWorkspace,目标走统一解析(与观察、门控、状态块同一个 ActionTarget)。
    public static func live(target: ActionTarget) -> ForegroundGuard {
        ForegroundGuard(
            frontmostPID: { await MainActor.run { NSWorkspace.shared.frontmostApplication?.processIdentifier } },
            target: target,
            activate: { pid in await ActivationWaiter.activate(pid: pid, timeout: activationTimeout) },
            awaitIdleInput: { await awaitIdleInput(limit: inputWaitLimit) },
            pointerOwnerPID: {
                guard let location = CGEvent(source: nil)?.location else { return nil }
                return CoordinateOwnership.ownerPID(at: location)
            })
    }

    /// 距最近一次键鼠操作(按键、左右键按下、拖拽、滚轮,取最近的那个)不足静止间隔就睡到够为止,
    /// 按住左键期间一律等(可能正在拖),直到上限。
    /// 降级(fail-open):没有「输入监控」权限时事件时间读不准,不等、直接放行切前台——
    /// 宁可偶尔打断用户,也不让每一步都卡满上限再失败
    static func awaitIdleInput(limit: Duration) async -> Bool {
        guard listenEventAccess else { return true }
        let deadline = ContinuousClock.now + limit
        while true {
            let held = CGEventSource.buttonState(.combinedSessionState, button: .left)
            guard let wait = inputWait(idle: secondsSinceLastInput(), leftButtonHeld: held) else { return true }
            guard ContinuousClock.now + wait <= deadline else { return false }
            try? await Task.sleep(for: wait)
            if Task.isCancelled { return false }
        }
    }

    /// 还要等多久(nil = 已静止):按住左键时每 100ms 再看一次,否则睡到静止间隔够为止
    static func inputWait(idle: TimeInterval, leftButtonHeld: Bool) -> Duration? {
        if leftButtonHeld { return .milliseconds(100) }
        guard idle < inputQuietInterval else { return nil }
        return .milliseconds(Int((inputQuietInterval - idle) * 1000) + 10)
    }

    /// 算「在操作」的事件:按键、左右键(及其他键)按下、拖拽、滚轮
    static let activityEvents: [CGEventType] = [
        .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown,
        .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel,
    ]

    static func secondsSinceLastInput() -> TimeInterval {
        activityEvents.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? .infinity
    }
}

extension ForegroundGuard {
    /// 输入监控权限自检:进程内只查一次(static let 惰性求值),结果记进标准错误(真机排查「操作中为什么没等」用)。
    /// 只查一次意味着运行中途授予权限要重启 Vela 才生效——在此之前一直按「没有权限」降级为不等
    static let listenEventAccess: Bool = {
        let granted = CGPreflightListenEventAccess()
        FileHandle.standardError.write(Data("[vela-tools] 输入监控权限:\(granted ? "有" : "无,操作静止检测降级为不等")\n".utf8))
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
