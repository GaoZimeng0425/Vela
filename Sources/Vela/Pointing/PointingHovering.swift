import AppKit
import ScreenContext
import Session
import StatusSurface

/// 选择器(ADR-0050)的悬停与滚轮:画什么、层级怎么换,纯函数与值类型,单测直接打。
/// 在飞的读任务与最新点挂在 `PointingOverlayView` 上(下面的扩展):
/// 照 Loupe 的节流——一次只挂一个读任务,新的移动覆盖旧的
@MainActor
enum PointingHovering {
    /// 悬停要画的一张卡:高亮的框与文字(第三行的提示是常量,两路共用)
    struct Card: Equatable {
        /// 高亮的框(屏幕点,左上原点;应用级落在指针所在的那扇窗口上)
        let highlight: CGRect
        /// 第一行:角色「标题」/ 窗口「标题」/ 应用「名」
        let title: String
        /// 第二行:从外到内的面包屑(最多三级,「›」连,写角色);应用级没有
        let breadcrumb: String
        /// 第三行的提示
        static let hint = "滚轮 换层级"
    }

    /// 链 + 选中的层级 → 卡(层级越界按最深一级兜;应用级的高亮换到那扇窗口上)
    static func card(for chain: ProbedChain, level: Int) -> Card {
        let level = chain.frames.indices.contains(level) ? level : 0
        let role = chain.roles[level]
        // 与记号胶囊、钉住的 summary 同一个口径(AXSnapshot.Element.displayText)
        let title = AXSnapshot.Element.displayText(role: role, label: chain.labels[level], appName: chain.appName)
        var breadcrumb = ""
        if role != "AXApplication" {
            // 从外到内:离根最近的两位祖先 + 选中的自己(祖先不足就写几级算几级),各写中文角色名
            // (给人读的口径,`chineseRole`;第一行标题与给模型的元素行仍是英文短名)
            let outer = stride(from: chain.frames.count - 1, through: level + 1, by: -1).prefix(2)
            let entries = outer.map { AXSnapshot.Element.chineseRole(chain.roles[$0]) }
                + [AXSnapshot.Element.chineseRole(role)]
            breadcrumb = entries.joined(separator: " › ")
        }
        let highlight = role == "AXApplication" ? (chain.windowFrame ?? chain.frames[level]) : chain.frames[level]
        return Card(highlight: highlight, title: title, breadcrumb: breadcrumb)
    }

    /// 卡的矩形:放高亮框上方居中(不盖住高亮),放不下(出界)放下方;水平夹进界内。
    /// `highlight` 与 `bounds` 同一坐标空间(y 向上)
    static func cardRect(of size: NSSize, above highlight: NSRect, in bounds: NSRect,
                         gap: CGFloat = DesignTokens.Spacing.sm) -> NSRect {
        let x = min(max(highlight.midX - size.width / 2, bounds.minX), max(bounds.minX, bounds.maxX - size.width))
        let aboveY = highlight.maxY + gap
        let y = aboveY + size.height <= bounds.maxY ? aboveY : highlight.minY - gap - size.height
        return NSRect(origin: NSPoint(x: x, y: max(y, bounds.minY)), size: size)
    }

    /// 滚轮换层级:精确滚动(触控板)按累计位移分级(每 40 点一级,惯性已被挡在外面);
    /// 滚轮(行单位)一格一级。向上(deltaY > 0)放宽到父节点、向下收窄,夹在 [0, count−1];
    /// 夹住时剩余位移作废(到顶再滚不攒着)
    static func level(after deltaY: CGFloat, accumulated: CGFloat, precise: Bool,
                      current: Int, count: Int, step: CGFloat = 40) -> (accumulated: CGFloat, level: Int) {
        let top = max(count - 1, 0)
        if !precise {
            let moved = deltaY > 0 ? 1 : (deltaY < 0 ? -1 : 0)
            return (0, min(max(current + moved, 0), top))
        }
        var rest = accumulated + deltaY
        var level = current
        while abs(rest) >= step {
            level += rest > 0 ? 1 : -1
            rest += rest > 0 ? -step : step
        }
        let clamped = min(max(level, 0), top)
        if clamped != level { rest = 0 }
        return (rest, clamped)
    }
}

// MARK: - 覆盖窗视图上的悬停状态机

extension PointingOverlayView {
    /// 鼠标移动:装填着选择器、没有一笔在进行时,记下最新点;一次只挂一个读任务,
    /// 有读在飞时只更新最新点(Loupe 的节流),读回来接着读
    func hoverMoved(to point: CGPoint) {
        guard loadedTool?() == .selector, !isPressing, hoverProbe != nil else { return }
        hoverPending = point
        guard hoverTask == nil else { return }
        startHoverRead()
    }

    private func startHoverRead() {
        guard let point = hoverPending, let probe = hoverProbe else { return }
        hoverPending = nil
        hoverTask = Task.detached(priority: .userInitiated) { [weak self] in
            let chain = probe(point) // 同步 AX IPC,在后台线程跑;超预算回 nil
            await MainActor.run { self?.hoverRead(finished: chain) }
        }
    }

    /// 读回来了:换元素回到默认层级,同一元素保持用户滚轮换过的层级;
    /// 读期间卸了装填的结果丢弃;还有新的点接着读。
    /// 该点最上层是菜单级窗口时把覆盖窗提到菜单之上(ADR-0057 决定 1),
    /// 挪回普通窗口、菜单收起(下一次读到普通链)或读不到链时落回
    func hoverRead(finished chain: ProbedChain?) {
        hoverTask = nil
        guard loadedTool?() == .selector else { return }
        if let chain {
            if chain != hoverChain { hoverLevel = chain.defaultIndex }
            hoverChain = chain
            onMenuRaised?(chain.topmostIsMenu)
        } else {
            hoverChain = nil
            hoverLevel = nil
            onMenuRaised?(false) // 读不到链:照旧落回
        }
        needsDisplay = true
        if hoverPending != nil { startHoverRead() }
    }

    /// 滚轮(momentumPhase 的惯性事件在 `scrollWheel` 里已被挡掉):换当前链上的层级
    func wheel(levelMovedBy deltaY: CGFloat, precise: Bool) {
        guard let chain = hoverChain, let current = hoverLevel,
              chain.frames.indices.contains(current) else { return }
        let (rest, level) = PointingHovering.level(
            after: deltaY, accumulated: wheelRest, precise: precise,
            current: current, count: chain.frames.count)
        wheelRest = rest
        if level != hoverLevel {
            hoverLevel = level
            needsDisplay = true // 高亮与卡跟着层级走
        }
    }

    /// 清掉悬停(卸装填、换了工具):高亮与卡一并收,提过的层级落回(ADR-0057);
    /// 在飞的读回来了也不落(见 `hoverRead`)
    func clearHover() {
        hoverChain = nil
        hoverLevel = nil
        hoverPending = nil
        wheelRest = 0
        onMenuRaised?(false)
        needsDisplay = true
    }
}
