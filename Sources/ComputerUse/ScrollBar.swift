import AgentCore
@preconcurrency import ApplicationServices
import Foundation

/// 一根竖向滚动条:位置 0(顶)到 1(底)
protocol ScrollBarAccessing: Sendable {
    func value() -> Double?
    func setValue(_ value: Double)
    /// 可视高与内容总高(点);读不到 = nil
    func heights() -> (visible: Double, content: Double)?
}

/// 后台滚动的首选路:直接设滚动条位置,读回核对
enum ScrollBarScroll {
    /// 一行按多少点算
    static let lineHeight = 16.0
    /// 读不到内容高度时,一行按总行程的多少算
    static let fallbackStep = 0.02
    /// 设完位置等应用刷新的上限
    static let settleLimit: Duration = .milliseconds(150)
    static let pollStep: Duration = .milliseconds(15)

    /// nil = 这根滚动条读不了或设了没动,调用方换定向滚轮。dy 正 = 向上
    static func scroll(_ bar: some ScrollBarAccessing, dyLines: Double) async -> ToolResult? {
        guard let before = bar.value() else { return nil }
        let up = dyLines > 0
        if up ? before <= 0 : before >= 1 {
            return ToolResult(effect: .confirmed, detail: "已经滚到\(up ? "顶" : "底")了,没有可滚的")
        }
        let step: Double
        if let heights = bar.heights(), heights.content > heights.visible {
            step = lineHeight / (heights.content - heights.visible)
        } else {
            step = fallbackStep
        }
        let target = min(1, max(0, before - dyLines * step))
        bar.setValue(target)
        guard let after = await moved(bar, from: before) else { return nil }
        let end = after <= 0 ? ",到顶了" : (after >= 1 ? ",到底了" : "")
        return ToolResult(effect: .confirmed, detail: "已在后台滚动 \(Int(dyLines)) 行(位置 \(Int(after * 100))%\(end))")
    }

    /// 应用刷新位置可能慢一拍:有上限地等它变;到点没变 = nil。马上补滚轮的话会滚两次
    private static func moved(_ bar: some ScrollBarAccessing, from before: Double) async -> Double? {
        let deadline = ContinuousClock.now + settleLimit
        while let now = bar.value() {
            if now != before { return now }
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return nil }
            try? await Task.sleep(for: pollStep)
        }
        return nil
    }
}

struct LiveScrollBar: ScrollBarAccessing, @unchecked Sendable {
    /// 向上找滚动区最多几层
    static let maxClimb = 10

    let area: AXUIElement
    let bar: AXUIElement

    /// pid 应用在该点下所在的滚动区的竖向滚动条
    static func find(pid: pid_t, at point: CGPoint) -> LiveScrollBar? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success else { return nil }
        for _ in 0..<maxClimb {
            guard let node = hit else { return nil }
            AXUIElementSetMessagingTimeout(node, 0.2)
            if AXRead.value(node, kAXRoleAttribute) as? String == kAXScrollAreaRole,
               let bar = AXRead.element(node, kAXVerticalScrollBarAttribute) {
                return LiveScrollBar(area: node, bar: bar)
            }
            hit = AXRead.element(node, kAXParentAttribute)
        }
        return nil
    }

    func value() -> Double? { (AXRead.value(bar, kAXValueAttribute) as? NSNumber)?.doubleValue }

    func setValue(_ value: Double) {
        AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, value as CFNumber)
    }

    func heights() -> (visible: Double, content: Double)? {
        guard let visible = AXRead.frame(area)?.height,
              let content = AXRead.elements(area, kAXChildrenAttribute)
                  .filter({ AXRead.value($0, kAXRoleAttribute) as? String != kAXScrollBarRole })
                  .compactMap({ AXRead.frame($0)?.height }).max()
        else { return nil }
        return (visible, content)
    }
}
