import AppKit
import Foundation
import AgentCore
import ScreenContext

/// 发往前台的动作之前,确保前台是要操作的应用、而不是 Vela 自己。
///
/// 对话窗口打字发送后留在前面(ADR-0021 第 4 条 2026-12-14 改正:不再发送即交还焦点)。
/// 按键、不带 ref 的打字、坐标点击、滚动、截屏都落在前台或屏幕最上层:前台是 Vela 时
/// 会落进对话窗口自己。所以这些动作执行前先把目标应用切到前台、等它真到前台(有上限)再动手;
/// 切不过去就让这一步失败并说明原因,不打进对话窗口。
///
/// 目标 = 元素属主(带 ref 的动作)或 Vela 以外最近在前台的应用(FrontmostTracker 记的)。
/// 前台本来就不是 Vela(语音路径、open_app 之后)时什么都不做,不重复激活。
public struct ForegroundGuard: Sendable {
    private let selfIsFrontmost: @Sendable () async -> Bool
    private let target: @Sendable () -> FrontmostApp?
    private let activate: @Sendable (pid_t) async -> Bool

    /// - selfIsFrontmost: 此刻前台是不是 Vela 自己
    /// - target: Vela 以外最近在前台的应用(取不到 = nil)
    /// - activate: 把 pid 切到前台并等它真到前台;到点没到返回 false
    public init(
        selfIsFrontmost: @escaping @Sendable () async -> Bool,
        target: @escaping @Sendable () -> FrontmostApp?,
        activate: @escaping @Sendable (pid_t) async -> Bool
    ) {
        self.selfIsFrontmost = selfIsFrontmost
        self.target = target
        self.activate = activate
    }

    /// 不做切换(测试与不在 Vela 进程里跑的装配:前台永远当作不是 Vela)
    public static let inactive = ForegroundGuard(selfIsFrontmost: { false }, target: { nil }, activate: { _ in true })

    /// 动作前调用:nil = 可以动手;非 nil = 这一步不执行,原样作为工具结果返回。
    /// `owner`:动作对象的属主进程(带 ref 时已知),优先于最近前台应用。
    public func prepare(owner: pid_t? = nil) async -> ToolResult? {
        guard await selfIsFrontmost() else { return nil }
        let recent = target()
        guard let pid = owner ?? recent?.pid else {
            return ToolResult(effect: .rejected,
                              detail: "前台是 Vela 的对话窗口,不知道要操作哪个应用,这一步没有执行——先用 open_app 打开要操作的应用")
        }
        guard await activate(pid) else {
            let name = recent?.pid == pid ? recent?.localizedName : nil
            return ToolResult(effect: .rejected,
                              detail: "没能把「\(name ?? "要操作的应用")」切到前台(前台仍是 Vela 的对话窗口),这一步没有执行——可以先用 open_app 打开它再试")
        }
        return nil
    }
}

extension ForegroundGuard {
    /// 真机装配:前台读 NSWorkspace,目标取 FrontmostTracker 的 effectiveFrontmost,切换有上限。
    public static func live(target: @escaping @Sendable () -> FrontmostApp?,
                            timeout: Duration = .milliseconds(500)) -> ForegroundGuard {
        ForegroundGuard(
            selfIsFrontmost: {
                await MainActor.run {
                    NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
                }
            },
            target: target,
            activate: { pid in await activateAndWait(pid: pid, timeout: timeout) })
    }

    /// 协作式激活:Vela 在前台,先让出再请对方激活(只调 activate 系统可能不批准);
    /// 轮询等它真到前台,到点仍没到返回 false。
    @MainActor
    static func activateAndWait(pid: pid_t, timeout: Duration) async -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return false }
        NSApp.yieldActivation(to: app)
        app.activate()
        let deadline = ContinuousClock.now + timeout
        while NSWorkspace.shared.frontmostApplication?.processIdentifier != pid, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }
}
