import AppKit
import CoreGraphics
import Foundation

/// 该点下查到的控件,还没钉(`AXSnapshotter.resolvePoint` 查到后钉进 ref 表)。
/// 两个查到同一个元素算同一个(AX 元素按 `CFEqual` 比)
struct ProbedElement: Hashable {
    let element: AXUIElement
    let pid: pid_t
    let info: PointNodeInfo
    let appName: String

    static func == (lhs: ProbedElement, rhs: ProbedElement) -> Bool { CFEqual(lhs.element, rhs.element) }

    func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
}
