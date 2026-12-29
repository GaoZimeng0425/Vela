import AgentCore
import AppKit
import Foundation

/// 动作目标(ADR-0021 第 4 条 2026-12-14 改正):这件任务要操作的应用,全进程唯一的解析处。
/// 观察(`AXSnapshotter.capture`)、find_control、确认门控、前台守卫、状态块里的动作目标都调它,不各算各的。
/// 每次工具调用的「落点应用」(带 ref 按元素属主)由 `LandingExecutor` 只算一次、绑进 `ActionTarget.landing`,
/// 门控与前台守卫读同一个结果——门控判的就是动作真正落下的应用。
///
/// 顺序:元素属主(带 ref 的动作)→ 这件任务的目标(`TaskTarget`)→ 用户指的这批的应用(ADR-0051,
/// 组装根接 `PointingPins`)→ Vela 以外最近在前台的应用。
/// 任务一旦有目标,不管 Vela 在不在前台、用户自己切去了哪个应用,都以它为准;
/// 只有 open_app,或目标为空时的那次观察,才改目标。
public struct ActionTarget: Sendable {
    public enum Resolution: Sendable, Equatable {
        case app(FrontmostApp)
        /// 元素属主或这件任务的目标已退出(名字取记下时的)
        case exited(name: String?)
        /// open_app 打开了却认不出进程(`TaskTarget.unknownName`):绝不退到用户在用的应用
        case unrecognized(name: String)
        /// 没有任务目标,也没有 Vela 以外最近在前台的应用
        case none

        public var app: FrontmostApp? {
            if case .app(let app) = self { app } else { nil }
        }
    }

    private let recent: @Sendable () -> FrontmostApp?
    private let running: @Sendable (pid_t) -> FrontmostApp?

    private let front: @Sendable () -> pid_t?

    /// 用户指的这批的应用(PointingPins 钉一批时记;没有钉着的批 = nil)
    private let pointed: @Sendable () -> FrontmostApp?

    /// - recent: Vela 以外最近在前台的应用(真机是 FrontmostTracker.effectiveFrontmost)
    /// - front: 此刻真正在前台的进程(Vela 也算;默认 NSWorkspace)
    /// - running: 按 pid 查运行中的应用(已退出 = nil;默认 NSRunningApplication)
    /// - pointed: 用户指的这批的应用(默认没有;组装根接 PointingPins 记下的那一个)
    /// 此刻真正在前台的进程:判坐标点击落给谁时与工具同一个口径
    func frontmostPID() -> pid_t? { front() }

    public init(recent: @escaping @Sendable () -> FrontmostApp?,
                running: (@Sendable (pid_t) -> FrontmostApp?)? = nil, front: (@Sendable () -> pid_t?)? = nil,
                pointed: @escaping @Sendable () -> FrontmostApp? = { nil }) {
        self.recent = recent
        self.running = running ?? Self.liveRunning
        self.front = front ?? { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        self.pointed = pointed
    }

    public func resolve(owner: pid_t? = nil) -> Resolution {
        if let owner { return running(owner).map(Resolution.app) ?? .exited(name: nil) }
        if let name = TaskTarget.current?.unknownName { return .unrecognized(name: name) }
        if let task = TaskTarget.current?.app {
            guard let live = running(task.pid) else { return .exited(name: task.name) }
            return .app(FrontmostApp(pid: live.pid, localizedName: live.localizedName ?? task.name, bundleID: live.bundleID))
        }
        // 用户指的这批:已退出的当没有,落到最近前台(ADR-0051)
        if let pointed = pointed(), let live = running(pointed.pid) {
            return .app(FrontmostApp(pid: live.pid, localizedName: live.localizedName ?? pointed.localizedName, bundleID: live.bundleID))
        }
        return recent().map(Resolution.app) ?? .none
    }

    /// 这一次工具调用的落点应用(LandingExecutor 绑定;调用之外为 nil)
    @TaskLocal public static var landing: Resolution?

    /// 此刻该按谁判:在一次工具调用里 = 这次的落点应用;调用之外 = 动作目标
    public func current() -> Resolution { Self.landing ?? resolve() }

    /// 确认门控用(终端回车等规则按它判;调用里就是落点应用)
    public var bundleID: String? { current().app?.bundleID }
    /// 前台操作放行卡用:这次调用的落点应用名
    /// 没有本地化名的退回 bundleID:空名字会让所有无名应用共用一条放行记忆
    public var landingName: String? {
        current().app.flatMap { $0.localizedName ?? $0.bundleID }
    }

    /// 状态块里的动作目标用
    public var name: String? { resolve().app?.localizedName }

    /// 一次工具调用的落点应用:带 ref 的按元素属主,否则动作目标
    public func resolve(for call: ToolCall, elements: any ElementResolving) -> Resolution {
        // 按键不用 ref,落点也不跟着它走
        let ref = call.name == "press_key" ? nil : call.string("ref")?.trimmingCharacters(in: .whitespaces)
        let owner = ref.flatMap { $0.isEmpty ? nil : elements.element(for: $0)?.ownerPID }
        return resolve(owner: owner)
    }

    @Sendable static func liveRunning(_ pid: pid_t) -> FrontmostApp? {
        FrontmostApp.live(pid: pid)
    }
}

/// 落点解析:每次工具调用算一次落点应用(`ActionTarget.resolve(for:elements:)`),绑进 `ActionTarget.landing`
/// 再交给内层——门控(GatedExecutor 的 frontmostBundleID)与工具里的前台守卫读同一个结果,不各算各的。
/// 必须包在门控外面。
public struct LandingExecutor: ToolExecuting {
    public let specs: [ToolSpec]
    private let inner: any ToolExecuting
    private let target: ActionTarget
    private let elements: any ElementResolving

    public init(inner: any ToolExecuting, target: ActionTarget, elements: any ElementResolving) {
        self.specs = inner.specs
        self.inner = inner
        self.target = target
        self.elements = elements
    }

    public func execute(_ call: ToolCall) async throws -> ToolResult {
        let landing = target.resolve(for: call, elements: elements)
        return try await ActionTarget.$landing.withValue(landing) { try await inner.execute(call) }
    }
}
