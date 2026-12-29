import AgentCore
import AppKit
@preconcurrency import ApplicationServices
import Foundation

// MARK: - 元素句柄(工具按 ref 操作)

/// AXPress 的结局。`uncertain` = 动作消息已发出但结果不确定(超时/应用忙/执行了仍报错)——
/// 调用方**不得**再补一次坐标点击(会双击:消息发两遍、复选框点回原状,评审 H2;票 E1 起涵盖一切错误码)。
public enum PressOutcome: Sendable, Equatable {
    case pressed
    case unsupported
    case uncertain
}

extension PressOutcome {
    /// 统一效果词表映射(票 A-1):AX API 无回执 → delivered;
    /// 可能已入队 → uncertain(禁盲重试);不支持 → rejected(可换法)。
    public var actionEffect: ActionEffect {
        switch self {
        case .pressed: return .delivered
        case .uncertain: return .uncertain
        case .unsupported: return .rejected
        }
    }
}

/// 快照里一个元素的活句柄(AXUIElement 不外泄;值语义描述 + 动作)。
public protocol UIElementHandle: Sendable {
    /// 人读描述:"button「发送」"
    var summary: String { get }
    var isTextInput: Bool { get }
    /// 实时读 frame(元素可能已移动/消失;nil = 已失效)
    func currentFrame() -> CGRect?
    /// AXPress(按钮/链接/菜单项)
    func press() -> PressOutcome
    /// 设为焦点并**核实**焦点真的过去了(输入框「点进去」);false = 没过去
    func focus() -> Bool
    /// 票 D2:元素属主进程(type_text 聚焦后等它到前台再注入用);nil = 未知。
    /// 必须是协议 requirement 才有动态派发(票 A-3 的静态派发坑)
    var ownerPID: pid_t? { get }
    /// 角色与标签(门控认控件名用)
    var role: String { get }
    var label: String { get }
    /// 自己与上面两级,由近到远(门控用)
    func gateControls() -> [GateControl]
}

extension UIElementHandle {
    public var ownerPID: pid_t? { nil }
    public var role: String { "" }
    public var label: String { "" }
    public func gateControls() -> [GateControl] {
        [GateControl(role: role, label: label, isTextInput: isTextInput)]
    }
}

/// 按 ref 取最近一次快照里的元素。
public protocol ElementResolving: Sendable {
    func element(for ref: String) -> (any UIElementHandle)?
    /// `pid` 这个应用在屏幕点下的控件(坐标点击改走语义点击用;不钉、不进 ref 表)。
    /// 同步 AX IPC,有预算;查不到 / 它没有窗口盖住该点 → nil(调用方按坐标点)。
    func element(at point: CGPoint, in pid: pid_t) -> (any UIElementHandle)?
    /// 点下的元素(不限角色)与上面两级,由近到远(门控认控件名;只读)
    func controls(at point: CGPoint, in pid: pid_t) -> [GateControl]
    /// 有键盘焦点的控件
    func focusedControl(in pid: pid_t) -> GateControl?
    /// 焦点窗口的默认按钮(回车按的那个)
    func defaultButton(in pid: pid_t) -> GateControl?
}

extension ElementResolving {
    public func element(at point: CGPoint, in pid: pid_t) -> (any UIElementHandle)? { nil }
    public func controls(at point: CGPoint, in pid: pid_t) -> [GateControl] { [] }
    public func focusedControl(in pid: pid_t) -> GateControl? { nil }
    public func defaultButton(in pid: pid_t) -> GateControl? { nil }
}

/// 票 D1:定向查询结果——命中元素 + 「可能不全」标注(收满上限/预算截断,评审 P1-1)。
public struct ControlSearch: Sendable, Equatable {
    public let elements: [AXSnapshot.Element]
    public let truncated: Bool

    public init(elements: [AXSnapshot.Element], truncated: Bool) {
        self.elements = elements
        self.truncated = truncated
    }
}

// MARK: - 真实现

/// 前台窗口 AX 快照器:采快照并持有本轮 ref → 元素表(下一次快照整体替换)。
/// 同一实例由传感器(采)与工具(按 ref 操作)共享——组装层注入。
/// AX 调用是同步 IPC:本类方法应在非主线程调用(传感器/工具都在非隔离 async 上下文)。
public final class AXSnapshotter: ElementResolving, @unchecked Sendable {
    private let lock = NSLock()
    private var table: [String: AXElementHandle] = [:]
    private var refs = RefAllocator<AXUIElement>()
    /// 用户指点钉住的元素(ADR-0019):不受 DFS 预算/过滤影响,每次快照都进表与观察,直到放掉;
    /// 双归属——一个元素可被多批同钉,放掉一批只摘走它的归属
    private var pinnedTable = PointingPinTable()
    /// 还开着的指点批的代号(ADR-0019):查找落表守卫认它;每批一个、单调发号,releasePointing(owner:) 作废
    private var liveGenerations: Set<UInt64> = []
    private var lastCapturedRefs: Set<String> = []
    /// 票 D1:搜索命中的句柄——换表保活(评审 P0-1:每步工具调用前都 observe→整表替换,
    /// 搜索句柄活不过下一步 click 就是必败死循环);指点全收尾时随 releasePointing 清空。
    /// 每次搜索 ≤10 条,同一个元素只占一格;运行没有步数上限,只随搜到过的不同元素增长。
    private var searched: [String: AXElementHandle] = [:]
    /// 票 C5:pid → 启动代;同 pid 不同代 = 回收,视为没 prime 过(值是 Optional:记录时
    /// 进程已死存 nil,读不到代的死 pid 保持旧语义「每 pid 一次」)
    private var primedPIDs: [pid_t: UInt64?] = [:]
    private let processToken: @Sendable (pid_t) -> UInt64?
    private let builder: SnapshotBuilder
    private let wallBudget: Duration
    private let reader: ClosureAXReader
    private let frontmost: @Sendable () -> FrontmostApp?
    /// 看谁:动作目标(任务目标优先,否则 Vela 以外最近在前台的应用;观察与 find_control 用)
    private let target: ActionTarget
    /// 应用的焦点窗口(测试注入点:核对 find_control 搜的是哪个进程)
    private let focusedWindow: @Sendable (pid_t) -> AXUIElement?
    /// 票 B2:Chromium AX 开关设置器(测试注入点)。默认设 Manual + Enhanced 两个属性,
    /// 任一 set 成功 = 该 app 认了开关(原生 app 拒绝这两个属性,零副作用)。
    private let chromiumPrimer: @Sendable (AXUIElement) -> Bool
    /// 票 B2:物化等待预算(测试可调小)
    private let chromiumSettleBudget: Duration

    /// 单节点读取(测试注入点:护栏生效时应零调用)
    typealias NodeRead = (AXUIElement) -> (info: AXNodeInfo, children: [AXUIElement])

    public init(
        builder: SnapshotBuilder = SnapshotBuilder(),
        wallBudget: Duration = .milliseconds(600),
        frontmost: (@Sendable () -> FrontmostApp?)? = nil,
        reader: ((AXUIElement) -> (info: AXNodeInfo, children: [AXUIElement]))? = nil,
        chromiumPrimer: (@Sendable (AXUIElement) -> Bool)? = nil,
        chromiumSettleBudget: Duration = .seconds(2),
        processToken: (@Sendable (pid_t) -> UInt64?)? = nil,
        target: ActionTarget? = nil,
        focusedWindow: (@Sendable (pid_t) -> AXUIElement?)? = nil
    ) {
        let frontmost = frontmost ?? FrontmostApp.liveSource
        self.target = target ?? ActionTarget(recent: frontmost)
        self.focusedWindow = focusedWindow ?? { Self.copyElement(AXUIElementCreateApplication($0), kAXFocusedWindowAttribute) }
        self.builder = builder
        self.wallBudget = wallBudget
        self.reader = ClosureAXReader(body: reader ?? LiveAXReader().read)
        self.frontmost = frontmost
        self.chromiumPrimer = chromiumPrimer ?? { element in
            // ocu 两个属性都设:部分 Chromium 版本只认 AXEnhancedUserInterface
            let manual = AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            let enhanced = AXUIElementSetAttributeValue(element, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            return manual == .success || enhanced == .success
        }
        self.chromiumSettleBudget = chromiumSettleBudget
        self.processToken = processToken ?? ProcessIdentity.startToken
        // 全局 AX 消息超时:卡死的 app 最多拖 1s(默认 6s)
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1.0)
    }

    /// 采动作目标(`ActionTarget`:任务目标优先,否则 Vela 以外最近在前台的应用)焦点窗口的快照;
    /// 读不到窗口时返回只有应用名的空快照。目标是 Vela 自身或取不到:空快照、清 ref 表,绝不向自身进程发 AX(工单 22)。
    /// 任务目标已退出:空快照、清 ref 表,提示用 open_app 重新打开。
    /// async(票 B2):首遇 Chromium 系 app 设完 AX 开关后树要异步物化,空树时轮询重采 ≤2s。
    public func capture() async -> AXSnapshot {
        switch target.resolve() {
        case .app(let app):
            return await capture(app)
        case .exited(let name):
            replaceTable([:])
            return AXSnapshot(appName: "(这件任务的目标应用「\(name ?? "未知")」已退出——用 open_app 重新打开要操作的应用)",
                              elements: pinnedElements(excluding: []))
        case .unrecognized(let name):
            replaceTable([:])
            return AXSnapshot(appName: "(请求打开了「\(name)」但没认出它的进程——用 list_apps 看准确名字再 open_app)",
                              elements: pinnedElements(excluding: []))
        case .none:
            replaceTable([:])
            return AXSnapshot(appName: "(未知)", elements: pinnedElements(excluding: []))
        }
    }

    private func capture(_ app: FrontmostApp) async -> AXSnapshot {
        guard !app.isSelf else {
            replaceTable([:])
            return AXSnapshot(appName: "(无有效前台应用)", elements: pinnedElements(excluding: []))
        }
        let pid = app.pid
        let appElement = AXUIElementCreateApplication(pid)
        let needsSettle = primeChromiumIfNeeded(appElement, pid: pid)

        let appName = app.localizedName ?? "(未知)"
        let bundleID = app.bundleID ?? ""
        guard let window = Self.copyElement(appElement, kAXFocusedWindowAttribute) else {
            replaceTable([:])
            return AXSnapshot(appName: appName, bundleID: bundleID, elements: pinnedElements(excluding: []), pid: pid)
        }

        var result = buildAndSwap(window, pid: pid)
        // 票 B2(T2.5 两阶段物化):set 成功 ≠ 树就绪,Chromium 的 AX 树是异步长出的,
        // 首轮常是空树。刚 prime 过且空 → 轮询重采(ocu 30×0.1s / agent-desktop 2s / cua 4s,取 2s)。
        let settleDeadline = ContinuousClock.now.advanced(by: chromiumSettleBudget)
        if Self.needsMaterializeSettle(
            primerSucceeded: needsSettle,
            hasElements: !result.elements.isEmpty, hasTexts: !result.texts.isEmpty) {
            await Self.settleLoop(
                budget: chromiumSettleBudget,
                isEmpty: { result.elements.isEmpty && result.texts.isEmpty },
                rebuild: { [self] in
                    // 重建墙钟 = min(常规预算, settle 剩余):不然 20 次 × 600ms 的构造性
                    // 最坏要 12s(评审 P2-4)
                    let remaining = ContinuousClock.now.duration(to: settleDeadline)
                    result = buildAndSwap(window, pid: pid, wall: min(wallBudget, max(remaining, .zero)))
                })
        }

        return AXSnapshot(
            appName: appName, bundleID: bundleID,
            windowTitle: Self.copyString(window, kAXTitleAttribute),
            elements: result.elements + pinnedElements(excluding: Set(result.elements.map(\.ref))),
            texts: result.texts,
            selectedText: Self.selectedText(appElement), truncated: result.truncated, pid: pid)
    }

    /// 票 B2:物化等待触发条件(纯谓词,组合单测):刚 prime 且 Chromium 认了开关 + 树全空。
    /// 原生 app 两个 set 都被拒 → false,不等待。
    static func needsMaterializeSettle(primerSucceeded: Bool, hasElements: Bool, hasTexts: Bool) -> Bool {
        primerSucceeded && !hasElements && !hasTexts
    }

    /// 一次整窗构建 + 换 ref 表(首采与 B2 settle 轮询共用;wall = 本次墙钟覆盖,settle 用)。
    private func buildAndSwap(_ window: AXUIElement, pid: pid_t, wall: Duration? = nil) -> SnapshotBuilder.Result<AXUIElement> {
        let deadline = ContinuousClock.now.advanced(by: wall ?? wallBudget)
        // 编号按元素身份跨快照稳定(CFEqual);capture 由会话串行调用,这里持锁只为与工具读表互斥
        let result = lock.withLock {
            defer { self.refs.commit() }
            return builder.build(
                root: window, reader: reader,
                shouldStop: { ContinuousClock.now > deadline },
                ref: { self.refs.ref(for: $0) },
                // 票 B1 环检测:同一元素会以不同 CF 包装对象从不同父节点回来,身份必须与
                // CFEqual 同源 → CFHash 当集合键(等价于 agent-desktop 的指针集合);
                // CFHashCode 是 64 位无符号,bitPattern 转换防高位陷阱(评审 P1-1)
                identity: { Int(bitPattern: CFHash($0)) })
        }
        replaceTable(result.handles.reduce(into: [:]) { table, entry in
            let element = result.elements.first { $0.ref == entry.key }
            table[entry.key] = AXElementHandle(
                element: entry.value, pid: pid,
                summary: element.map { "\(AXSnapshot.Element.shortRole($0.role))「\($0.label)」" } ?? entry.key,
                isTextInput: element?.isTextInput ?? false,
                role: element?.role ?? "", label: element?.label ?? "")
        })
        return result
    }

    /// 票 B2:物化等待——还空就睡 100ms 重建,拿到内容或预算耗尽为止;任务取消立即退出。
    static func settleLoop(
        budget: Duration, poll: Duration = .milliseconds(100),
        isEmpty: () -> Bool, rebuild: () -> Void
    ) async {
        let deadline = ContinuousClock.now.advanced(by: budget)
        while ContinuousClock.now < deadline, isEmpty() {
            try? await Task.sleep(for: poll)
            if Task.isCancelled { return }
            rebuild()
        }
    }

    public func element(for ref: String) -> (any UIElementHandle)? {
        lock.withLock { table[ref] }
    }

    /// 坐标 → `pid` 这个应用在该点下的控件(同指点的 hit-test 与升到控件规则;不钉进 ref 表)。
    /// 只要这个应用自己有普通窗口盖住该点就查:不要求它在最上层、在前台,也不管 Vela 的窗口盖没盖着
    /// (后台操作,ADR-0015 第 6 条;AXPress 直接送给它,不经屏幕)。只认 AXPress 与真点击等价的控件角色——
    /// 其余(画布、行、单元格)交回坐标点击:AXPress 不带落点位置。查谁由调用方定(动作目标),这里不猜
    public func element(at point: CGPoint, in pid: pid_t) -> (any UIElementHandle)? {
        element(at: point, in: pid, budget: .milliseconds(250))
    }

    func element(at point: CGPoint, in pid: pid_t, budget: Duration) -> (any UIElementHandle)? {
        let deadline = ContinuousClock.now.advanced(by: budget)
        let expired = { ContinuousClock.now > deadline }
        guard !FrontmostApp.isSelf(pid), PidWindows.covers(pid: pid, point: point), !expired(),
              let hit = LivePointHitTest.element(at: point, pid: pid),
              let (element, info) = PointResolver.control(
                  from: hit, reader: LivePointReader(expired: expired), shouldStop: expired),
              PointResolver.coordinatePressRoles.contains(info.role)
        else { return nil }
        // hit-test 给元素设的 0.1s 短超时会被 press() 沿用:按钮里开 sheet 等慢动作会被误判为「不确定」
        AXUIElementSetMessagingTimeout(element, 1.0)
        return AXElementHandle(
            element: element, pid: pid,
            summary: "\(AXSnapshot.Element.shortRole(info.role))「\(info.label)」",
            isTextInput: SnapshotBuilder.textInputRoles.contains(info.role),
            role: info.role, label: info.label)
    }

    /// 票 D1:定向查询(find_control 工具背后)——动作目标(与观察同一个应用,`ActionTarget`)的焦点窗口树上
    /// 按文字搜可操作元素,命中分得**稳定 ref**(与快照同源:同元素同号),可直接 click(ref:)。
    /// 取不到目标 / 目标是自己 / 读不到窗口 → 空(与 capture 同护栏)。
    /// 不 commit:搜索命中写进 pending,下一次 capture 的 commit 一并带走——编号稳定,
    /// 且命中元素若下一轮快照还在,仍是同一个号。
    public func findControls(matching query: String, budget: Duration = .seconds(2)) -> ControlSearch {
        guard let app = target.resolve().app else { return ControlSearch(elements: [], truncated: false) }
        return findControls(matching: query, pid: app.pid, budget: budget)
    }

    /// 在指定进程的焦点窗口里搜(pid 来自统一解析;自身进程不发 AX)
    func findControls(matching query: String, pid: pid_t, budget: Duration) -> ControlSearch {
        guard !FrontmostApp.isSelf(pid), let window = focusedWindow(pid) else {
            return ControlSearch(elements: [], truncated: false)
        }
        let deadline = ContinuousClock.now.advanced(by: budget)
        let result = lock.withLock {
            builder.search(
                root: window, reader: reader, query: query,
                shouldStop: { ContinuousClock.now > deadline },
                ref: { self.refs.ref(for: $0) },
                identity: { Int(bitPattern: CFHash($0)) })
        }
        lock.withLock {
            for (key, node) in result.handles {
                if let existing = table[key] {
                    searched[key] = existing // 已有句柄照搬:保活过下一次整表替换(评审 P0-1)
                } else {
                    let element = result.elements.first { $0.ref == key }
                    let handle = AXElementHandle(
                        element: node, pid: pid,
                        summary: element.map { "\(AXSnapshot.Element.shortRole($0.role))「\($0.label)」" } ?? key,
                        isTextInput: element?.isTextInput ?? false,
                        role: element?.role ?? "", label: element?.label ?? "")
                    table[key] = handle
                    searched[key] = handle
                }
            }
        }
        return ControlSearch(elements: result.elements, truncated: result.truncated)
    }

    // MARK: - 指点(ADR-0019)

    /// 开一批指点:登记代号。此后这批的查找(generation 传的就是 owner)落表合法,直到 `releasePointing(owner:)`
    public func beginPointingBatch(_ owner: UInt64) {
        lock.withLock { liveGenerations.insert(owner) }
    }

    /// 还开着的指点批的代号(测试观测口:号什么时候登记、什么时候退,从这里断)
    var livePointingBatches: Set<UInt64> {
        lock.withLock { liveGenerations }
    }

    /// 屏幕点 → 该点下最上层他应用的控件 → 钉进 ref 表(已有沿用原号)。
    /// 同步 AX IPC,须在后台线程调用;超出 `budget` 或批次已收场 → nil(调用方按坐标兜底)。
    public func resolvePoint(
        _ point: CGPoint, generation: UInt64, budget: Duration = .milliseconds(250)
    ) -> PointedElement? {
        let deadline = ContinuousClock.now.advanced(by: budget)
        guard let found = Self.probe(point, expired: { ContinuousClock.now > deadline }) else { return nil }
        return pin(found, generation: generation, until: deadline)
    }

    // MARK: 选择器(ADR-0050)

    /// 屏幕点 → 指针下的节点链(最深在前,末位是应用根;默认层级 = 原爬级规则会选的那级)。
    /// 悬停用:同步 AX IPC,须在后台线程调用;超预算、命中窗口/应用本体(爬不出控件)→ nil,
    /// 这一次不高亮、不报错(Loupe 同款:读不到就当那个应用没响应)
    public func probeChain(at point: CGPoint, budget: Duration = .milliseconds(250)) -> ProbedChain? {
        let deadline = ContinuousClock.now.advanced(by: budget)
        return probeChainElements(at: point, expired: { ContinuousClock.now > deadline })?.chain
    }

    /// 选择器的「点 + 层级」:在该点现读一条链,钉 `level` 那一级(应用根钉成 AXApplication + 应用名)。
    /// 悬停期间用户滚轮换过层级,点击时按当时的下标钉;同步 AX IPC,须在后台线程调用;
    /// 超预算、层级越界或批次已收场 → nil(调用方按没认出兜底)
    public func pinChainLevel(
        at point: CGPoint, level: Int, generation: UInt64, budget: Duration = .milliseconds(250)
    ) -> PointedElement? {
        let deadline = ContinuousClock.now.advanced(by: budget)
        let expired = { ContinuousClock.now > deadline }
        guard let found = probeChainElements(at: point, expired: expired),
              found.chain.frames.indices.contains(level)
        else { return nil }
        return pin(element: found.nodes[level], pid: found.pid,
                   role: found.chain.roles[level], label: found.chain.labels[level],
                   appName: found.chain.appName, generation: generation, until: deadline)
    }

    /// 取链的真身:窗口清单找 pid → hit-test 取最深节点 → 沿父链读到应用根。
    /// 返回节点本体(钉任意层级要用)与链信息、pid
    private func probeChainElements(
        at point: CGPoint, expired: @escaping () -> Bool
    ) -> (nodes: [AXUIElement], chain: ProbedChain, pid: pid_t)? {
        guard let pid = LivePointHitTest.topmostForeignPID(at: point), !expired(),
              let hit = LivePointHitTest.element(at: point, pid: pid)
        else { return nil }
        let reader = LivePointReader(expired: expired)
        guard let found = PointResolver.chain(
            from: hit,
            appName: NSRunningApplication(processIdentifier: pid)?.localizedName ?? "",
            windowFrame: LivePointHitTest.topmostForeignWindowBounds(at: point),
            reader: reader,
            frame: { LiveAXReader.frame(of: $0) },
            title: { node, _ in Self.copyString(node, kAXTitleAttribute) },
            appRoot: { () -> AXUIElement? in
                let app = AXUIElementCreateApplication(pid)
                return reader.role(app) == "AXApplication" ? app : nil
            },
            same: { CFEqual($0, $1) },
            shouldStop: expired)
        else { return nil }
        return (nodes: found.nodes, chain: found.chain, pid: pid)
    }

    /// 屏幕点 → 该点下最上层他应用的控件,还没钉(resolvePoint 查到后钉进 ref 表)
    private static func probe(_ point: CGPoint, expired: @escaping () -> Bool) -> ProbedElement? {
        guard let pid = LivePointHitTest.topmostForeignPID(at: point), !expired(),
              let hit = LivePointHitTest.element(at: point, pid: pid),
              let (element, info) = PointResolver.control(
                  from: hit, reader: LivePointReader(expired: expired), shouldStop: expired)
        else { return nil }
        return ProbedElement(element: element, pid: pid, info: info,
                             appName: NSRunningApplication(processIdentifier: pid)?.localizedName ?? "")
    }

    /// 钉进 ref 表(已有沿用原号),记进指点钉住的表(按批记归属)
    private func pin(_ found: ProbedElement, generation: UInt64, until deadline: ContinuousClock.Instant) -> PointedElement? {
        pin(element: found.element, pid: found.pid, role: found.info.role, label: found.info.label,
            appName: found.appName, generation: generation, until: deadline)
    }

    /// 钉任意一个节点(ADR-0050 选择器放宽:原图钉只收 hit-test 的结果,机制本就对任意节点可用)。
    /// internal 是给「钉链上某级」的测试口;批号守卫照旧:没登记的批钉不了
    func pin(element: AXUIElement, pid: pid_t, role: String, label: String, appName: String,
             generation: UInt64, until deadline: ContinuousClock.Instant) -> PointedElement? {
        // 快照遍历期间持锁(最长墙钟预算):等锁也计入指点预算,等不到按无结果处理
        guard lock.lock(before: Date().addingTimeInterval(Self.seconds(until: deadline))) else { return nil }
        defer { lock.unlock() }
        guard liveGenerations.contains(generation) else { return nil }
        let ref = refs.pin(element)
        let brief = PinnedEntry(
            handle: AXElementHandle(
                element: element, pid: pid,
                // 与悬停卡、记号胶囊同一个口径:应用级「应用「名」」、窗口级「窗口「标题」」,不落成 other「…」(ADR-0050)
                summary: AXSnapshot.Element.displayText(role: role, label: label, appName: appName),
                isTextInput: SnapshotBuilder.textInputRoles.contains(role),
                role: role, label: label),
            role: role, label: label)
        pinnedTable.pin(ref: ref, owner: generation, brief: brief)
        table[ref] = brief.handle // 立即可用,不等下一次快照
        return PointedElement(ref: ref, role: role, label: label, appName: appName)
    }

    private static func seconds(until deadline: ContinuousClock.Instant) -> TimeInterval {
        let left = ContinuousClock.now.duration(to: deadline)
        return max(0, Double(left.components.seconds) + Double(left.components.attoseconds) / 1e18)
    }

    /// 一批收尾:作废它的代号,只放这一批钉住的(失去全部归属的 ref 摘表并解钉),其他批不动。
    /// 旧号不复用的纪律不破:解钉只是摘走保号,编号照旧单调。
    /// 指点全收尾(再没有钉住的、没有开着的批)时,搜索句柄随同一口径清掉(旧全放的清场语义)
    public func releasePointing(_ owner: UInt64) {
        lock.withLock {
            liveGenerations.remove(owner)
            let dropped = pinnedTable.release(owner)
            for (ref, brief) in dropped {
                if !lastCapturedRefs.contains(ref) { table.removeValue(forKey: ref) }
                refs.unpin(of: brief.handle.element)
            }
            if pinnedTable.isEmpty, liveGenerations.isEmpty {
                for ref in searched.keys where !lastCapturedRefs.contains(ref) { table.removeValue(forKey: ref) }
                searched = [:]
            }
        }
    }

    /// 前台应用焦点元素的选中文字(Edit 快路径用;不做整窗快照,一次 IPC 级别的开销)。
    /// 前台是 Vela 自身或无前台:返回空,不发 AX(工单 22)。
    /// 刻意不走 ActionTarget:选区在用户说话那一刻随这句话带走(语音入口,还没有任务,也就没有任务目标),
    /// 用户指的就是他眼前那个应用里选中的字——取 Vela 以外最近在前台的应用。
    public func focusedSelectedText(limit: Int = 4000) -> String {
        guard let app = frontmost(), !app.isSelf else { return "" }
        guard let focused = Self.copyElement(AXUIElementCreateApplication(app.pid), kAXFocusedUIElementAttribute) else { return "" }
        return String(Self.copyString(focused, kAXSelectedTextAttribute).prefix(limit + 1))
    }

    // MARK: - 私有

    /// 换表时钉住的元素与搜索命中的句柄照留;记下本次快照自己的 ref(解钉时不误删仍在屏上的)。
    private func replaceTable(_ newTable: [String: AXElementHandle]) {
        lock.withLock {
            lastCapturedRefs = Set(newTable.keys)
            table = Self.mergedTable(captured: newTable, pinned: pinnedTable.briefs, searched: searched)
        }
    }

    /// 表外保活句柄的合并(钉住 + 搜索命中;捕获的优先)。纯函数,单测锁存活语义(评审 P2-8)。
    static func mergedTable(
        captured: [String: AXElementHandle], pinned: [String: PinnedEntry], searched: [String: AXElementHandle]
    ) -> [String: AXElementHandle] {
        captured.merging(pinned.mapValues(\.handle)) { captured, _ in captured }
            .merging(searched) { captured, _ in captured }
    }

    /// 钉住的元素按观察元素渲染(实时读 frame;已离屏的不列,句柄仍留表)。
    private func pinnedElements(excluding refs: Set<String>) -> [AXSnapshot.Element] {
        let entries = lock.withLock { pinnedTable.entries.filter { !refs.contains($0.key) } }
        return entries.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }.compactMap { ref, entry in
            guard let frame = entry.brief.handle.currentFrame() else { return nil }
            return AXSnapshot.Element(
                ref: ref, role: entry.brief.role, label: entry.brief.label, value: "", frame: frame,
                focused: false, isTextInput: entry.brief.handle.isTextInput)
        }
    }

    /// Electron/Chromium 默认不暴露完整 AX 树,设开关后才吐(每进程一次)。
    /// 返回是否需要物化等待:首次设开关**且 app 认了**(任一属性 set 成功——
    /// 原生 app 拒绝这两个属性,自然不会触发等待)。
    private func primeChromiumIfNeeded(_ appElement: AXUIElement, pid: pid_t) -> Bool {
        // 票 C5:pid 被回收(同 pid 不同启动代)视为没 prime 过,重新 prime 新进程;
        // pid 已死(读不到代)保持旧语义——每个 pid 只试一次,失败的 set 反正也到不了谁
        let token = processToken(pid)
        let isNew: Bool = lock.withLock {
            if let known = primedPIDs[pid], known == token || token == nil { return false }
            primedPIDs[pid] = token
            return true
        }
        guard isNew else { return false }
        let accepted = chromiumPrimer(appElement)
        if !accepted {
            // set 没被认可能只是 app 启动忙(cannotComplete):回滚记账,下次 capture 重试,
            // 别把该 pid 整个会话判死(评审 P2-3)。原生 app 每次多两个被拒的 set,IPC 级代价
            lock.withLock { primedPIDs.removeValue(forKey: pid) }
        }
        return accepted
    }

    private static func selectedText(_ appElement: AXUIElement) -> String {
        guard let focused = copyElement(appElement, kAXFocusedUIElementAttribute) else { return "" }
        return String(copyString(focused, kAXSelectedTextAttribute).prefix(2000))
    }

    static func copyElement(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        // swiftlint:disable:next force_cast - 上面的 guard 核过 CFGetTypeID
        return (value as! AXUIElement)
    }

    static func copyString(_ element: AXUIElement, _ attribute: String) -> String {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return "" }
        return value as? String ?? ""
    }
}

extension PressOutcome {
    /// PerformAction 结果码分档(票 E1):**名单预查通过后**,任何错误码一律 uncertain——
    /// cua 实测(Finder #3835):app 执行了 press 仍返回 failure/actionUnsupported;
    /// agent-desktop 同判:Failure 的 disposition=uncertain,禁止回退链继续。
    /// `unsupported` 的唯一来源是动作名单预查(名单里没有 press)——那是 ClickTool
    /// 落坐标点击的合法前提;把「发出去过但报错」也当 unsupported 会双击。
    static func from(performError error: AXError) -> PressOutcome {
        error == .success ? .pressed : .uncertain
    }
}

/// 活句柄真实现。
struct AXElementHandle: UIElementHandle, @unchecked Sendable {
    let element: AXUIElement
    let pid: pid_t
    let summary: String
    let isTextInput: Bool
    var role = ""
    var label = ""
    var ownerPID: pid_t? { pid }

    func gateControls() -> [GateControl] {
        let live = AXSnapshotter.gateChain(from: element, pid: pid, deadline: .now.advanced(by: AXSnapshotter.gateBudget))
        return AXSnapshotter.filled(live, role: role, label: label)
    }

    func currentFrame() -> CGRect? {
        LiveAXReader.frame(of: element)
    }

    func press() -> PressOutcome {
        guard !FrontmostApp.isSelf(pid) else { return .unsupported } // 不替 Agent 按自己的按钮
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success,
              let actions = names as? [String], actions.contains(kAXPressAction as String)
        else { return .unsupported }
        // 票 E1:走到这里 = 名单已广告 press,动作消息已发出——之后的错误码
        // (failure/actionUnsupported/cannotComplete…)都可能是「已执行但报错」,
        // 一律 uncertain 禁止补坐标点击;不再当 unsupported。
        return PressOutcome.from(performError: AXUIElementPerformAction(element, kAXPressAction as CFString))
    }

    func focus() -> Bool {
        // 工单 22 护栏:句柄只能来自他应用的快照,这里再拦一道自身 pid
        guard !FrontmostApp.isSelf(pid) else { return false }
        let app = AXUIElementCreateApplication(pid)
        // 设属性返回 success ≠ 焦点真过去了(窗口非 key、自定义编辑器):读回比对
        _ = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        if isFocused(in: app) { return true }
        _ = AXUIElementSetAttributeValue(app, kAXFocusedUIElementAttribute as CFString, element)
        return isFocused(in: app)
    }

    private func isFocused(in app: AXUIElement) -> Bool {
        guard let focused = AXSnapshotter.copyElement(app, kAXFocusedUIElementAttribute) else { return false }
        return CFEqual(focused, element)
    }
}

/// 擦除注入的读取闭包(SnapshotBuilder.build 的 R 要具体类型)。
struct ClosureAXReader: AXTreeReading {
    let body: AXSnapshotter.NodeRead
    func read(_ node: AXUIElement) -> (info: AXNodeInfo, children: [AXUIElement]) { body(node) }
}

/// 批量读属性(每节点一次 IPC:AXUIElementCopyMultipleAttributeValues)。
struct LiveAXReader: AXTreeReading {
    /// internal:单测锁定顺序(read() 的下标提取与这份顺序严格耦合,评审 P2-5)
    static let attributes: [String] = [
        kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
        kAXPlaceholderValueAttribute, kAXPositionAttribute, kAXSizeAttribute,
        kAXEnabledAttribute, kAXFocusedAttribute, kAXChildrenAttribute,
        kAXSubroleAttribute, // 票 E4:密码框识别(网页密码框常是 AXTextField + secure subrole)
        kAXSelectedAttribute, // 票 B3:菜单栏折叠判定
        kAXVisibleChildrenAttribute, // 票 B4:子节点回退链(大列表只吐可见行)
        kAXRowsAttribute, // 票 B4:Outline/Table 的行常挂这里而不是 AXChildren
        kAXContentsAttribute, // 票 B4:滚动区内容
    ]
    /// 只对这些「可能可点」的容器角色额外查 action(每查一次多一次 IPC)
    private static let pressProbeRoles: Set<String> = ["AXGroup", "AXImage", "AXCell", "AXRow", "AXStaticText"]

    func read(_ node: AXUIElement) -> (info: AXNodeInfo, children: [AXUIElement]) {
        var raw: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(node, Self.attributes as CFArray, [], &raw) == .success,
              let values = raw as? [AnyObject], values.count == Self.attributes.count
        else { return (AXNodeInfo(role: ""), []) }

        func string(_ i: Int) -> String {
            if let s = values[i] as? String { return s }
            if let n = values[i] as? NSNumber { return n.stringValue } // 滑块/复选框的值是数字
            return ""
        }
        func bool(_ i: Int, default fallback: Bool) -> Bool {
            (values[i] as? NSNumber)?.boolValue ?? fallback
        }
        let role = string(0)
        let subrole = string(10)
        // 票 E4:密码字段一律不读 value(agent-desktop 同款门禁),防密码字符进 [eN] 表
        let secure = Self.isSecureTextField(role: role, subrole: subrole)
        var info = AXNodeInfo(
            role: role, title: string(1), desc: string(2),
            value: secure || Self.isAXValue(values[3]) ? "" : string(3),
            placeholder: string(4), frame: Self.frame(position: values[5], size: values[6]),
            enabled: bool(7, default: true), focused: bool(8, default: false),
            selected: bool(11, default: false)) // 票 D3:选中态进表(菜单项/标签页当前项)
        if Self.pressProbeRoles.contains(role), !(info.title.isEmpty && info.desc.isEmpty) {
            var names: CFArray?
            info.pressable = AXUIElementCopyActionNames(node, &names) == .success
                && ((names as? [String])?.contains(kAXPressAction as String) ?? false)
        }
        // 票 B3:未选中的菜单栏项在此截断——展开的菜单一项能吃掉九成节点预算(cua tree.rs 同款);
        // 选中(菜单已点开)才展开,点菜单栏项天然两段式
        let children: [AXUIElement]
        if Self.truncatesChildren(role: role, selected: bool(11, default: false)) {
            children = []
        } else {
            children = Self.mergedChildren(
                children: values[9], visibleChildren: values[12], rows: values[13], contents: values[14]
            ).compactMap { child -> AXUIElement? in
                // swiftlint:disable:next force_cast - 同一行先核 CFGetTypeID
                CFGetTypeID(child) == AXUIElementGetTypeID() ? (child as! AXUIElement) : nil
            }
        }
        return (info, children)
    }

    /// 票 B3:菜单栏折叠判定(纯函数,单测覆盖)。
    static func truncatesChildren(role: String, selected: Bool) -> Bool {
        role == "AXMenuBarItem" && !selected
    }

    /// 票 B4:子节点回退链(ocu AccessibilitySnapshot 同款,纯函数,单测覆盖)。
    /// AXVisibleChildren 优先且非空才用(大列表只吐可见行,天然省预算);
    /// AXChildren 明确是**空数组** = 确无子,直接返回空——不得再接 AXContents
    /// (agent-desktop:空 ≠ 缺,别把别人的子接上);其余按 AXChildren → AXRows → AXContents
    /// 依序合并、CFEqual 去重(表格行常同时挂在 Children 与 Rows 两处)。
    /// 批量读里缺失的属性以 AXValue(axError) 哨兵返回,`as? [AnyObject]` 自然为 nil =「缺」。
    static func mergedChildren(
        children: AnyObject?, visibleChildren: AnyObject?, rows: AnyObject?, contents: AnyObject?
    ) -> [AnyObject] {
        func elementArray(_ value: AnyObject?) -> [AnyObject]? { value as? [AnyObject] }
        if let visible = elementArray(visibleChildren), !visible.isEmpty { return visible }
        if let kids = elementArray(children), kids.isEmpty { return [] }
        // CFHash 分桶 + 桶内 CFEqual 确认(CF 契约:相等 ⇒ 哈希相等,去重语义与线性扫描
        // 完全一致)但 O(n)——大表格几千子时线性版是不可中断的 O(n²),会拖死整树采(评审 P0-1)
        var buckets: [Int: [AnyObject]] = [:]
        var merged: [AnyObject] = []
        for group in [elementArray(children), elementArray(rows), elementArray(contents)].compactMap({ $0 }) {
            for item in group {
                let hash = Int(bitPattern: CFHash(item))
                if buckets[hash]?.contains(where: { CFEqual($0, item) }) == true { continue }
                buckets[hash, default: []].append(item)
                merged.append(item)
            }
        }
        return merged
    }

    /// 票 E4:密码框判定——role 或 subrole 任一是 AXSecureTextField 即算
    /// (网页/Electron 的密码框常是 AXTextField + AXSecureTextField subrole)。
    static func isSecureTextField(role: String, subrole: String) -> Bool {
        SecureField.matches(role: role, subrole: subrole)
    }

    static func frame(of element: AXUIElement) -> CGRect? {
        var position: CFTypeRef?
        var size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success,
              let position, let size
        else { return nil }
        let rect = frame(position: position, size: size)
        return rect.width > 1 && rect.height > 1 ? rect : nil
    }

    private static func frame(position: AnyObject?, size: AnyObject?) -> CGRect {
        var point = CGPoint.zero
        var extent = CGSize.zero
        guard let position, let size, isAXValue(position), isAXValue(size),
              // swiftlint:disable:next force_cast - isAXValue 核过 CFGetTypeID
              AXValueGetValue(position as! AXValue, .cgPoint, &point),
              // swiftlint:disable:next force_cast - isAXValue 核过 CFGetTypeID
              AXValueGetValue(size as! AXValue, .cgSize, &extent)
        else { return .zero }
        return CGRect(origin: point, size: extent)
    }

    /// 批量读里缺失的属性以 AXValue(.axError) 占位;位置/尺寸也是 AXValue。
    private static func isAXValue(_ value: AnyObject) -> Bool {
        CFGetTypeID(value) == AXValueGetTypeID()
    }
}
