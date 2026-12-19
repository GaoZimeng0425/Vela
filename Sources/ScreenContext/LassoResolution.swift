import AppKit
import CoreGraphics
import Foundation

/// 圈选查出来的结果(ADR-0019 第 4 条)
public struct LassoResolution: Sendable, Equatable {
    /// 票数最多、已钉进 ref 表的那个;nil = 没认出(票数并列、超预算或代号已作废),调用方按坐标兜底
    public let winner: PointedElement?
    /// 落点:胜出元素那几票的重心;没认出是环的重心
    public let anchor: CGPoint

    public init(winner: PointedElement?, anchor: CGPoint) {
        self.winner = winner
        self.anchor = anchor
    }
}

/// 该点下查到的控件,还没钉:圈选先逐点查、投完票只钉胜出的那个。
/// 两个查到同一个元素算同一个(AX 元素按 `CFEqual` 比)
struct ProbedElement: Hashable {
    let element: AXUIElement
    let pid: pid_t
    let info: PointNodeInfo
    let appName: String

    static func == (lhs: ProbedElement, rhs: ProbedElement) -> Bool { CFEqual(lhs.element, rhs.element) }

    func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
}
