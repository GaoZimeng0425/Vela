import AgentCore
import Foundation
import SessionCore

/// 一次运行用前台的起止;`by` 是谁在用(主 Agent 或任务说明)
public enum ForegroundEvent: Sendable, Equatable {
    case began(by: String)
    case ended(by: String, apps: [String], used: Bool)

    /// 主 Agent 在用时的 `by`
    public static let mainAgent = "主 Agent"
}

/// 一个 Agent 用电脑要的那一套接线(主 Agent 与干活 Agent 共用,ADR-0037:同一种引擎、同一套)。
/// 组装根给;不接的(测试)用 `none`
public struct DesktopAccess: Sendable {
    /// 屏幕观察;看不看、什么时候看由 profile 的 `observesScreen` 定
    public var sensors: (any Sensing)?
    /// 状态块(已知应用、前台轨迹、已发现元素),与工具注册表共用同一份
    public var context: ContextState?
    public var frontmostBundleID: @Sendable () async -> String?
    /// Vela 以外的系统真实前台(状态块的前台轨迹)
    public var frontmostName: @Sendable () -> String?
    /// 这件事要操作的应用(状态块里单列)
    public var targetName: @Sendable () -> String?
    /// 这次调用的落点应用名(前台操作的放行卡与规则 id 用;在落点解析绑定的那次调用里读)
    public var landingName: @Sendable () -> String?
    /// 这次调用的落点应用进程
    public var landingPID: @Sendable () -> pid_t?
    /// 被带到前面过的应用:全机一份,两类 Agent 与 open_app 拿同一个
    public var shown: ShownMark
    /// 这次调用会按到的控件(高危规则认;在落点解析绑定的那次调用里读)
    public var landingControls: @Sendable (ToolCall) -> [GateControl]
    /// 前台开始用、用完了(告诉用户)
    public var onForeground: @Sendable (ForegroundEvent) -> Void
    /// 落点解析:包在门控外,门控与前台守卫读同一个结果
    public var landing: @Sendable (any ToolExecuting) -> any ToolExecuting
    /// 这次调用动不动屏幕(动了要先占上;组装根给 `ScreenTools.drivesScreen`)
    public var drivesScreen: @Sendable (ToolCall) -> Bool
    /// 屏幕占用登记:全机一份,两类 Agent 与任务池拿同一个
    public var occupancy: ScreenOccupancy

    public init(sensors: (any Sensing)? = nil, context: ContextState? = nil,
                frontmostBundleID: @escaping @Sendable () async -> String? = { nil },
                frontmostName: @escaping @Sendable () -> String? = { nil },
                targetName: @escaping @Sendable () -> String? = { nil },
                landingName: @escaping @Sendable () -> String? = { nil },
                landing: @escaping @Sendable (any ToolExecuting) -> any ToolExecuting = { $0 },
                drivesScreen: @escaping @Sendable (ToolCall) -> Bool = { _ in false },
                occupancy: ScreenOccupancy = ScreenOccupancy(),
                landingPID: @escaping @Sendable () -> pid_t? = { nil }, shown: ShownMark = ShownMark(),
                landingControls: @escaping @Sendable (ToolCall) -> [GateControl] = { _ in [] },
                onForeground: @escaping @Sendable (ForegroundEvent) -> Void = { _ in }) {
        self.landingControls = landingControls
        self.onForeground = onForeground
        self.landingPID = landingPID
        self.shown = shown
        self.sensors = sensors
        self.context = context
        self.frontmostBundleID = frontmostBundleID
        self.frontmostName = frontmostName
        self.targetName = targetName
        self.landingName = landingName
        self.landing = landing
        self.drivesScreen = drivesScreen
        self.occupancy = occupancy
    }

    /// 不接电脑(测试与只用自己那几个工具的装配)
    public static var none: DesktopAccess { DesktopAccess() }
}

/// 这次动不了屏幕的原因
enum ScreenBlock: Equatable {
    case locked
    case heldBy(ScreenOccupancy.Holder)
}

/// 一次运行(干活 Agent 的一件任务、主 Agent 的一轮)与屏幕的关系:占没占、这一步看不看。
/// 运行开头 `begin`、收尾 `end`(出错、被停都要走到)
@MainActor
final class ScreenSession {
    private let holder: ScreenOccupancy.Holder
    private let occupancy: ScreenOccupancy
    private let observation: ScreenObservation
    private let context: ContextState?
    /// 这次运行用没用前台;收尾时 `endForeground` 取走
    let foreground: ForegroundUse
    private let report: @Sendable (ForegroundEvent) -> Void
    /// 这次运行用过屏幕了
    private(set) var used = false
    /// 这一批输入带着指向、要求看一眼(ADR-0051):没占屏也让按需观察出列
    private var requested = false
    /// 占用是这次运行占上的(任务池替它占的不算,由任务池放)
    private var acquired = false
    /// 开工时别人占着屏幕、任务态没清成:自己第一次占上时补清
    private var owesFreshState = false

    init(holder: ScreenOccupancy.Holder, occupancy: ScreenOccupancy, observation: ScreenObservation,
         context: ContextState?, onForeground: @escaping @Sendable (ForegroundEvent) -> Void = { _ in }) {
        let who = holder.label
        report = onForeground
        foreground = ForegroundUse { onForeground(.began(by: who)) }
        self.holder = holder
        self.occupancy = occupancy
        self.observation = observation
        self.context = context
    }

    /// 这一步要不要采屏幕观察、带状态块
    var observing: Bool {
        // 锁着时不采:看到的只会是锁屏
        guard !occupancy.isLocked else { return false }
        return switch observation {
        case .never: false
        // 别人占着屏幕时不采:采回来的是它正在操作的画面,还会摘掉它这轮的元素(ref 表是全机一份的)
        case .onDemand: (used || requested) && (occupancy.holder.map { $0.id == holder.id } ?? true)
        case .everyStep: occupancy.holder.map { $0.id == holder.id } ?? true
        }
    }

    /// 开工:每步都看的从这里起算任务态;`claiming`(profile 的 usesScreen)的开工就占——占不上的等第一次动屏幕时再说
    func begin(claiming: Bool) async {
        if claiming, occupancy.claim(holder) == .acquired { acquired = true }
        // 别人占着时不清:状态块是全机一份的,正归它用
        guard observation == .everyStep else { return }
        if observing { await context?.beginNewConversation() } else { owesFreshState = true }
    }

    /// 要动屏幕了:占上(或本来就是自己的)返回 nil,动不了返回原因
    func use() async -> ScreenBlock? {
        switch occupancy.claim(holder) {
        case .locked: return .locked
        case .busy(let other): return .heldBy(other)
        case .acquired: acquired = true
        case .alreadyHeld: break
        }
        guard !used else { return nil }
        used = true
        // 按需看屏幕的:任务态从第一次用到屏幕起算(这之后才轮到它,不会清掉别人正在用的)
        if observation == .onDemand || owesFreshState {
            owesFreshState = false // 这条路清过了,`freshenIfOwed` 不再清
            await context?.beginNewConversation()
        }
        return nil
    }

    /// 这一批输入带着指向(ADR-0051):叫醒按需观察——每步都采、第一条请求就带着「用户指了」的元素清单,
    /// **不占屏幕**(不抢干活 Agent 的屏幕,真正动手时照旧走 `use()`)。任务态从现在起算,与第一次用到屏幕同款;
    /// 只对按需看的起作用,已用过或已叫醒过的不重清。别人正占着屏幕时不清全机一份的状态块、也不采,
    /// 欠下来,屏幕空出来之后第一次真采(`freshenIfOwed`)或第一次动屏幕(`use`)前补清
    func requestObservation() async {
        guard observation == .onDemand, !used, !requested else { return }
        requested = true
        if occupancy.holder.map({ $0.id == holder.id }) ?? true {
            await context?.beginNewConversation()
        } else {
            owesFreshState = true
        }
    }

    /// 欠着的任务态(开工或叫醒时别人正占着屏幕):轮到自己真采观察前补一次清,只补一次
    func freshenIfOwed() async {
        guard owesFreshState else { return }
        owesFreshState = false
        guard !used else { return } // 动过屏幕的已经清过
        await context?.beginNewConversation()
    }

    nonisolated var isMainAgent: Bool { holder.id == AgentProfile.mainID }

    /// 前台用完了就说一声;取走即清,可以多调几次
    func endForeground() {
        guard let ended = foreground.end() else { return }
        report(.ended(by: holder.label, apps: ended.apps, used: ended.used))
    }

    func end() {
        endForeground()
        requested = false
        guard acquired else { return }
        acquired = false
        occupancy.release(id: holder.id)
    }
}

/// 按需看屏幕:这一步该看才采(`Sensing.isDue`)
struct OnDemandSensor: Sensing {
    let inner: any Sensing
    let screen: ScreenSession

    func isDue() async -> Bool { await screen.observing }
    func observe() async -> Observation {
        // 叫醒(或开工)时欠下的任务态,第一次真采之前补清
        await screen.freshenIfOwed()
        return await inner.observe()
    }
}

/// 状态块跟着屏幕观察走:这一步不看屏幕就不带
struct ScreenStateContext: RuntimeContextProviding {
    let inner: any RuntimeContextProviding
    let screen: @Sendable @MainActor () -> ScreenSession?

    func render() async -> String {
        guard await screen()?.observing == true else { return "" }
        return await inner.render()
    }
}

/// 动屏幕的调用先占屏幕:别人在用就当场不执行,说清楚是谁、可以怎么办。
/// 包在只读规划档里面(那一档挡下的不占)、门控外面(别让用户放行完了才发现用不了)
struct ScreenClaimingExecutor: ToolExecuting {
    let inner: any ToolExecuting
    let screen: ScreenSession
    let drivesScreen: @Sendable (ToolCall) -> Bool
    /// 这次运行真有的工具:编出来的名字不占屏幕
    let names: Set<String>

    var specs: [ToolSpec] { inner.specs }

    func execute(_ call: ToolCall) async throws -> ToolResult {
        guard names.contains(call.name), drivesScreen(call), let block = await screen.use() else {
            return try await inner.execute(call)
        }
        let detail = switch block {
        case .locked: Self.locked(call.name, mainAgent: screen.isMainAgent)
        case .heldBy(let other): Self.busy(call.name, by: other, names: names)
        }
        return ToolResult(effect: .refused, detail: detail)
    }

    static func locked(_ tool: String, mainAgent: Bool) -> String {
        let advice = mainAgent
            ? "别原样再试,也别原地等:要动屏幕的部分用 dispatch_task 派给电脑操作,解锁后自动开工。"
            : "别原样再试:先做不用屏幕的部分,做不下去就收口,写明做到哪一步了(解锁后可以接着做)。"
        return "屏幕锁着,\(tool) 没有执行。\(advice)"
    }

    static func busy(_ tool: String, by holder: ScreenOccupancy.Holder, names: Set<String>) -> String {
        let advice = names.contains(MainAgentToolName.dispatchTask)
            ? "别原样再试,也别干等:可以用 dispatch_task 带 task_id 与 notice 给它捎话、先做不用屏幕的部分,或等它的结果回来再动屏幕。"
            : "别原样再试:先做不用屏幕的部分,做不下去就收口,写明屏幕被谁占着。"
        return "屏幕现在归\(holder.label)在用,\(tool) 没有执行。\(advice)"
    }
}

/// 放行卡可能答得晚(解锁时弹、点「允许」时又锁上了):工具执行前再认一次锁屏(ADR-0073 决定 18)。
/// 包在门控里面
struct LockRecheckExecutor: ToolExecuting {
    let inner: any ToolExecuting
    let screen: ScreenSession
    let occupancy: ScreenOccupancy
    let drivesScreen: @Sendable (ToolCall) -> Bool

    var specs: [ToolSpec] { inner.specs }

    func execute(_ call: ToolCall) async throws -> ToolResult {
        if drivesScreen(call), await occupancy.isLocked {
            let detail = ScreenClaimingExecutor.locked(call.name, mainAgent: screen.isMainAgent)
            return ToolResult(effect: .refused, detail: detail)
        }
        return try await inner.execute(call)
    }
}

/// 说不出要操作哪个应用时,不带 ref 的动作当场不执行(`TargetlessAction`)。
/// 包在占屏幕里面(这一步之后就看屏幕了,看过再做)、门控外面
struct KnownTargetExecutor: ToolExecuting {
    let inner: any ToolExecuting

    var specs: [ToolSpec] { inner.specs }

    func execute(_ call: ToolCall) async throws -> ToolResult {
        if let refusal = TargetlessAction.refusal(for: call) { return ToolResult(effect: .refused, detail: refusal) }
        return try await inner.execute(call)
    }
}

/// 前台轨迹只在这次运行看着屏幕时记:状态块是全机一份的,没用屏幕的那一方(如只跑命令的主 Agent)
/// 不往里写,免得改掉正在用屏幕的任务看到的动作目标
struct WhileObservingExecutor: ToolExecuting {
    let watched: any ToolExecuting
    let plain: any ToolExecuting
    let screen: ScreenSession

    var specs: [ToolSpec] { plain.specs }

    func execute(_ call: ToolCall) async throws -> ToolResult {
        try await (screen.observing ? watched : plain).execute(call)
    }
}

/// 两类 Agent 的执行器链(ADR-0037 第 5、6 条),只有这一处:只读规划档(挡下的不到门控)→ 预算(拦连环 look)→ 占屏幕 →
/// 前台轨迹(看屏幕的才有)→ 落点解析 → 目录核对(编出来的名字不到门控)→ 目标核对 → 门控(一条规则链合成一张卡,ADR-0025 第 9 节)→ 工具。
/// 模型看到的目录每次现读(派活那几条定义会随重新加载换),所以另包一层:目录走不过门控的那份,调用走整条链
@MainActor
func agentExecutorChain(tools: any ToolExecuting, desktop: DesktopAccess, screen: ScreenSession, observesScreen: Bool,
                        approver: any Approving, permissions: PermissionState?,
                        conversation: ConversationApprovals, session: SessionLog) -> any ToolExecuting {
    // 规则链每条执行器链建一份:「这次运行动没动过手」记在前台规则里
    let unlocked = LockRecheckExecutor(inner: tools, screen: screen, occupancy: desktop.occupancy,
                                       drivesScreen: desktop.drivesScreen)
    let gated = GatedExecutor(
        inner: unlocked, chain: .standard(shown: desktop.shown), approver: approver,
        scene: { call in
            GateScene(bundleID: await desktop.frontmostBundleID(), appName: desktop.landingName(),
                      appPID: desktop.landingPID(), controls: { desktop.landingControls(call) })
        },
        conversation: conversation, permissions: permissions, foreground: screen.foreground,
        onDecision: { GateRecording.append($0, to: session) }) // 门控裁决记进这场会话(ADR-0033 第 11.3 节)
    // 还不知道操作谁的动作在门控前就挡掉:不让用户对着一张说不出应用的卡点放行
    let landed = desktop.landing(KnownTools(inner: KnownTargetExecutor(inner: gated))) // 门控按这次的落点应用判(带 ref 按元素属主)
    let tracked: any ToolExecuting = (observesScreen ? desktop.context : nil).map {
        ContextTrackingExecutor(inner: landed, state: $0, frontmostName: desktop.frontmostName, targetName: desktop.targetName)
    } ?? landed
    let claiming = ScreenClaimingExecutor(
        inner: WhileObservingExecutor(watched: tracked, plain: landed, screen: screen),
        screen: screen, drivesScreen: desktop.drivesScreen, names: Set(tools.specs.map(\.name)))
    return LiveCatalog(
        catalog: PlanningLimitedTools(inner: KnownTools(inner: tools), permissions: permissions),
        chain: PlanningLimitedTools(inner: StreakBudgetExecutor(inner: claiming, budgets: ["look": 2]),
                                    permissions: permissions))
}

/// 一次运行的任务局部值(两类 Agent 共用)。看屏幕的记自己的动作目标(目标为空时的那次观察、open_app 成功时更新;
/// 观察、find_control、门控、前台守卫、状态块经 ActionTarget 以它为准),不看的一律退回 Vela 以外最近在前台的应用。
/// 后台命令按运行隔离(ADR-0039):每次运行新建一份登记处,运行结束——完成、失败、被停都一样——全部终止
/// (半路停下的命令不知道做到了哪一步);装配没给工厂的不包,run_script 那时放不了后台
@MainActor
func withRunScope<R>(observesScreen: Bool, backgroundScripts: (@Sendable () -> any BackgroundScripting)?,
                     _ body: () async -> R) async -> R {
    let scripts = backgroundScripts?()
    let result = await TaskTarget.$current.withValue(observesScreen ? TaskTarget() : TaskTarget.current) {
        await BackgroundScripts.$current.withValue(scripts) { await body() }
    }
    await scripts?.terminateAll()
    return result
}
