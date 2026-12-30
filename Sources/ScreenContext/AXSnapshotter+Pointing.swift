import AppKit
@preconcurrency import ApplicationServices
import Foundation

// MARK: - 指点(ADR-0019)与选择器(ADR-0050)

//
// 只服务指点的成员从 AXSnapshotter.swift 搬到这里(纯搬家:不改逻辑、不改签名、不重命名);
// 共用的存储属性(lock、table、refs、pinnedTable、liveGenerations、lastCapturedRefs、searched)
// 在类体里放宽成了 internal,其余成员的可见性保持原样。

extension AXSnapshotter {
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

    /// 框选一批最多钉几处(ADR-0057 决定 2):对齐旧圈选取点投票的记忆数字与「记号 + 「用户指了」行」
    /// 的可读性,也是按特征重找等成本的护栏;连点式指向不设限
    static let boxSelectionLimit = 9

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
                   appName: found.chain.appName, generation: generation, until: deadline,
                   pathRoles: Array(found.chain.roles[0...level].reversed()))
    }

    /// 选择器的拖框多选(ADR-0057 决定 2):现读一条链(与悬停同口,含菜单放宽)拿窗口节点——取链点先按下点
    /// (`pressedAt`,框的一个角),读不到链再退框左上角(见 `chainProbePoints`);对该窗口做一次带预算的树遍历
    /// (复用 `SnapshotBuilder.build` 的全套护栏:节点/深度/子上限/环检测;元素上限放到与节点上限同量级——
    /// 快照默认的 80 个是给模型看的元素行数,大窗口里排在后面的元素不该因此静默收不到),收「与框相交且中心在框内」
    /// 的可操作元素,按 (minY, minX) 排序(从上到下、从左到右)截前 9 个,逐个钉(批号守卫照旧)。
    /// 预算到了就收手,已读到的照常过滤、钉住(不标注「可能还有」)。
    /// 返回各处钉住的元素与它的记号锚点(元素框右下角,胶囊不盖元素);一个都没收到 → 空数组。
    /// 同步 AX IPC,须在后台线程调用
    public func pinElements(
        in box: CGRect, pressedAt: CGPoint, generation: UInt64, budget: Duration = .milliseconds(250)
    ) -> [(element: PointedElement, anchor: CGPoint)] {
        let deadline = ContinuousClock.now.advanced(by: budget)
        let expired = { ContinuousClock.now > deadline }
        // 取链(与悬停同口):拿 pid、应用名与遍历根(链里从深到浅的第一个窗口;菜单链没有窗口级,退到菜单或应用根)
        var found: (nodes: [AXUIElement], chain: ProbedChain, pid: pid_t)?
        for point in Self.chainProbePoints(forBox: box, pressedAt: pressedAt) {
            found = probeChainElements(at: point, expired: expired)
            if found != nil || expired() { break } // 读到了不再试;预算已到,退路也读不出
        }
        guard let found, !expired() else { return [] }
        let roles = found.chain.roles
        let root = zip(found.nodes, roles).first { $1 == "AXWindow" }?.0
            ?? zip(found.nodes, roles).first { $1 == "AXMenu" || $1 == "AXMenuBar" }?.0
            ?? found.nodes.last
        guard let windowNode = root else { return [] }
        // 带预算的树遍历(与快照同一套护栏;ref 不用真号,本地假号足够);元素上限放到节点上限,见上
        var walker = builder
        walker.elementBudget = builder.nodeBudget
        let result = walker.build(
            root: windowNode, reader: reader,
            shouldStop: expired,
            identity: { Int(bitPattern: CFHash($0)) })
        // 框内可操作元素:与框相交且中心在框内,按阅读顺序排,截前 9 个,逐个钉
        var pinned: [(element: PointedElement, anchor: CGPoint)] = []
        for element in Self.boxCaught(result.elements, in: box) {
            guard let node = result.handles[element.ref] else { continue }
            guard let target = pin(element: node, pid: found.pid, role: element.role, label: element.label,
                                   appName: found.chain.appName, generation: generation, until: deadline)
            else { continue } // 批号无效等:这一处钉不上,按没收到算
            pinned.append((element: target, anchor: CGPoint(x: element.frame.maxX, y: element.frame.maxY)))
        }
        return pinned
    }

    /// 框选取链的候选点(纯函数,单测直接打):先按下点,读不到链再退框左上角——从右下往左上拖时
    /// 框的左上角可能落到另一扇窗口上,那棵树不是用户按下时指着的;按下点就是左上角时只读一次
    static func chainProbePoints(forBox box: CGRect, pressedAt: CGPoint) -> [CGPoint] {
        pressedAt == box.origin ? [pressedAt] : [pressedAt, box.origin]
    }

    /// 框内收什么(纯函数,单测直接打):与框相交且中心在框内的元素,按 (minY, minX) 排
    /// (从上到下、从左到右),截前 `boxSelectionLimit` 个
    static func boxCaught(_ elements: [AXSnapshot.Element], in box: CGRect) -> [AXSnapshot.Element] {
        Array(elements
            .filter { box.intersects($0.frame) && box.contains($0.center) }
            .sorted { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }
            .prefix(boxSelectionLimit))
    }

    /// 取链的真身:窗口清单找 pid → hit-test 取最深节点 → 沿父链读到应用根。
    /// 只服务选择器(ADR-0057 决定 1):取链放宽到菜单级(`allowMenu`),链带回「最上层是菜单」的
    /// 标记,悬停读回时据此提/落覆盖窗层级;坐标点击等其余调用方的守卫原样保留。
    /// 返回节点本体(钉任意层级要用)与链信息、pid
    private func probeChainElements(
        at point: CGPoint, expired: @escaping () -> Bool
    ) -> (nodes: [AXUIElement], chain: ProbedChain, pid: pid_t)? {
        guard let pid = LivePointHitTest.topmostForeignPID(at: point, allowMenu: true), !expired(),
              let hit = LivePointHitTest.element(at: point, pid: pid)
        else { return nil }
        let isMenu = LivePointHitTest.topmostIsMenuWindow(at: point)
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
            shouldStop: expired,
            topmostIsMenu: isMenu)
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
    /// internal 是给「钉链上某级」的测试口;批号守卫照旧:没登记的批钉不了。
    /// 钉的时候存指纹(ADR-0057 决定 3):对钉住的节点单读一次 kAXIdentifierAttribute(一次 IPC,锁外读,
    /// 不拖长快照遍历期间的锁);菜单角色不存指纹不重找(瞬态,菜单收起就该报失效)
    func pin(element: AXUIElement, pid: pid_t, role: String, label: String, appName: String,
             generation: UInt64, until deadline: ContinuousClock.Instant, pathRoles: [String] = []) -> PointedElement? {
        let fingerprint: ElementFingerprint? = ElementFingerprint.isMenuRole(role)
            ? nil
            : ElementFingerprint(role: role, identifier: Self.copyString(element, kAXIdentifierAttribute),
                                 label: label, pathRoles: pathRoles)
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
            role: role, label: label, fingerprint: fingerprint)
        pinnedTable.pin(ref: ref, owner: generation, brief: brief)
        table[ref] = brief.handle // 立即可用,不等下一次快照
        _ = refindFailures.remove(ref) // 重钉(同 ref 再钉):负缓存清掉,再失效可以再找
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
                _ = refindFailures.remove(ref) // 解钉:负缓存一并清(ADR-0057)
            }
            if pinnedTable.isEmpty, liveGenerations.isEmpty {
                for ref in searched.keys where !lastCapturedRefs.contains(ref) { table.removeValue(forKey: ref) }
                searched = [:]
            }
        }
    }

    // MARK: ref 失效按特征重找(ADR-0057 决定 3)

    /// 重找的墙钟预算:一次性兜底,比悬停的 250ms 宽、比观察的 600ms 紧
    static let refindBudget: Duration = .milliseconds(500)

    /// 用 ref 拿「还能操作的」元素(ADR-0057 决定 3;`ElementResolving` 的覆盖)。
    /// 快路径零额外开销:非钉住的 ref(快照、find_control)与没存指纹的钉住(菜单角色)原样返回;
    /// 钉住的句柄活着(实时 frame 读得出)也原样返回。句柄死了且带指纹 → 现场重找(属主应用的焦点窗口,
    /// DFS 带路径角色),唯一过线才改绑;失败一次记负缓存,不再反复烧预算。
    /// 同步 AX IPC(判活一次 frame 读、重找一次 DFS),须在后台线程调用
    public func operationalElement(for ref: String) -> (any UIElementHandle)? {
        guard let handle: AXElementHandle = lock.withLock({ table[ref] }) else { return nil }
        guard let entry = lock.withLock({ pinnedTable.entries[ref] }), let fingerprint = entry.brief.fingerprint
        else { return handle }
        guard handle.currentFrame() == nil else { return handle } // 活着:原样返回
        guard !lock.withLock({ refindFailures.contains(ref) }) else { return handle } // 失败过:照旧报失效
        guard let rebound = refindByFingerprint(ref: ref, fingerprint: fingerprint, pid: handle.pid)
        else { return handle }
        return rebound
    }

    /// 按指纹重找:焦点窗口树上 DFS,角色与钉住指纹相同的节点逐个打分,唯一过线的那个改绑
    /// (钉表与表的句柄同换,摘要沿用第一次的,与「同 ref 再钉」同口径);不过线或不唯一 → nil 并记负缓存。
    /// 同步 AX IPC,须在后台线程调用
    private func refindByFingerprint(ref: String, fingerprint: ElementFingerprint, pid: pid_t) -> AXElementHandle? {
        guard !FrontmostApp.isSelf(pid), let window = focusedWindow(pid) else {
            lock.withLock { _ = refindFailures.insert(ref) }
            return nil
        }
        let deadline = ContinuousClock.now.advanced(by: Self.refindBudget)
        var nodes: [AXUIElement] = []
        var scores: [Int?] = []
        var stack: [(node: AXUIElement, depth: Int, path: [String])] = [(window, 0, [])]
        var seen = Set<Int>()
        while let (node, depth, path) = stack.popLast() {
            guard ContinuousClock.now < deadline else { break } // 预算到收手:已读的照样打分
            if !seen.insert(Int(bitPattern: CFHash(node))).inserted { continue } // 环/共享子树
            guard depth <= builder.maxDepth else { continue }
            let (info, children) = reader.read(node)
            let pathRoles = info.role.isEmpty ? path : path + [info.role]
            if info.role == fingerprint.role {
                nodes.append(node)
                scores.append(ElementFingerprint.matchScore(
                    fingerprint, candidateRole: info.role, candidateIdentifier: info.identifier,
                    candidateLabels: Self.candidateLabels(from: info), candidatePathRoles: pathRoles))
            }
            stack.append(contentsOf: children.prefix(builder.childCap).reversed()
                .map { ($0, depth + 1, pathRoles) })
        }
        guard let winner = ElementFingerprint.bindingIndex(of: scores), nodes.indices.contains(winner)
        else {
            lock.withLock { _ = refindFailures.insert(ref) }
            return nil
        }
        let found = nodes[winner]
        // 改绑:钉表与表的句柄同换(摘要沿用第一次的);重找期间钉已解走 → 按失败收场
        let rebound = lock.withLock { () -> AXElementHandle? in
            guard let entry = pinnedTable.entries[ref] else { return nil }
            let old = entry.brief.handle
            let handle = AXElementHandle(
                element: found, pid: pid, summary: old.summary, isTextInput: old.isTextInput,
                role: old.role, label: old.label, refoundByFingerprint: true)
            _ = pinnedTable.rebind(ref: ref, handle: handle)
            table[ref] = handle
            return handle
        }
        if rebound == nil { lock.withLock { _ = refindFailures.insert(ref) } }
        return rebound
    }

    /// 候选节点的全部标签口径(ADR-0057):钉的路径不同、标签口径不同——链钉是 PointLabel 口径
    /// (title → desc → 值级角色的 value → placeholder,折行截 60),框选钉是元素表口径
    /// (title → desc → placeholder,截 80)。同一次 DFS 读都拿得到,零额外 IPC
    static func candidateLabels(from info: AXNodeInfo) -> [String] {
        var pointTexts: [String] = []
        for attribute in PointNodeInfo.labelAttributes(forRole: info.role) {
            switch attribute {
            case kAXTitleAttribute: pointTexts.append(info.title)
            case kAXDescriptionAttribute: pointTexts.append(info.desc)
            case kAXValueAttribute: pointTexts.append(info.value)
            case kAXPlaceholderValueAttribute: pointTexts.append(info.placeholder)
            default: break
            }
        }
        let isTextInput = SnapshotBuilder.textInputRoles.contains(info.role)
        let tableLabel = String(([info.title, info.desc, info.placeholder].first { !$0.isEmpty }
                ?? (isTextInput ? "" : String(info.value.prefix(40)))).prefix(80))
        return Set([PointLabel.first(of: pointTexts), tableLabel]).filter { !$0.isEmpty }
    }
}
