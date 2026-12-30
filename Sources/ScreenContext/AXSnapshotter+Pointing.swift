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
}
