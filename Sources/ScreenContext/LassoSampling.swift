import CoreGraphics
import Foundation

/// 圈选(ADR-0019 第 4 条):环内多点采样,各查该点下的控件,多数投票。这里是不碰 AX 的两段纯逻辑——
/// 采样与投票;真的去查元素在 `AXSnapshotter.resolveLasso`
public enum LassoSampling {
    /// 采样点上限:每个点是一次 hit-test(各带 IPC),整次圈选只有 250ms 预算,多了做不完
    public static let defaultLimit = 9

    /// 网格的分数位置:3×3,都不在包围盒的边上
    private static let fractions: [CGFloat] = [1.0 / 6, 1.0 / 2, 5.0 / 6]
    /// 两个采样点离得比这近就算同一个
    private static let samePoint: CGFloat = 1

    /// 环内的采样点:先重心,再是包围盒里 3×3 网格上落在环里的那些,离重心近的在前——
    /// 预算用完时先采到的是最有代表性的。只有一个点的笔画就是那一点
    public static func points(inside loop: [CGPoint], limit: Int = defaultLimit) -> [CGPoint] {
        let loop = folded(loop)
        guard let center = centroid(of: loop) else { return [] }
        let box = loop.reduce(CGRect.null) { $0.union(CGRect(x: $1.x, y: $1.y, width: 0, height: 0)) }
        let grid = fractions.flatMap { fx in fractions.map { fy in CGPoint(x: box.minX + box.width * fx, y: box.minY + box.height * fy) } }
        let inside = grid.filter { contains($0, loop: loop) }.sorted { distance($0, center) < distance($1, center) }
        var kept: [CGPoint] = []
        for sample in [center] + inside where !kept.contains(where: { distance($0, sample) < samePoint }) {
            kept.append(sample)
            if kept.count == limit { break }
        }
        return kept
    }

    /// 点是否在环里(边上算在内)。不到三个点的笔画退化成一个点或一条线段:离它们 1pt 以内算在里头
    public static func contains(_ point: CGPoint, loop: [CGPoint]) -> Bool {
        let loop = folded(loop)
        if loop.count <= 1 { return loop.first.map { distance(point, $0) <= samePoint } ?? false }
        if loop.count == 2 { return distanceToSegment(point, loop[0], loop[1]) <= samePoint }
        // 射线法:从这一点向右数穿过几条边,奇数次在里头
        var crossings = 0
        for index in loop.indices {
            let from = loop[index]
            let to = loop[(index + 1) % loop.count]
            let straddles = (from.y > point.y) != (to.y > point.y)
            if straddles, point.x < from.x + (to.x - from.x) * (point.y - from.y) / (to.y - from.y) { crossings += 1 }
        }
        if crossings % 2 == 1 { return true }
        // 画在边上的点:射线数不出奇偶,单独认
        return loop.indices.contains { distanceToSegment(point, loop[$0], loop[($0 + 1) % loop.count]) <= samePoint }
    }

    /// 各点的平均;没有点是 nil
    public static func centroid(of points: [CGPoint]) -> CGPoint? {
        guard !points.isEmpty else { return nil }
        let sum = points.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        return CGPoint(x: sum.x / CGFloat(points.count), y: sum.y / CGFloat(points.count))
    }

    /// 去掉挨着的重复点与首尾重复的点(笔画起收笔常落在同一处)
    private static func folded(_ loop: [CGPoint]) -> [CGPoint] {
        var folded: [CGPoint] = []
        for point in loop where folded.last.map({ distance($0, point) >= samePoint }) ?? true {
            folded.append(point)
        }
        if folded.count > 1, let first = folded.first, let last = folded.last, distance(first, last) < samePoint {
            folded.removeLast()
        }
        return folded
    }

    private static func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }

    private static func distanceToSegment(_ point: CGPoint, _ from: CGPoint, _ to: CGPoint) -> CGFloat {
        let dx = to.x - from.x, dy = to.y - from.y
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 0 else { return distance(point, from) }
        let t = min(max(((point.x - from.x) * dx + (point.y - from.y) * dy) / lengthSquared, 0), 1)
        return distance(point, CGPoint(x: from.x + t * dx, y: from.y + t * dy))
    }
}

/// 多数投票(ADR-0019 第 4 条):逐个采样点问 `probe`,预算用完就停。票数最多的要严格多于第二名才算认出——
/// 圈住的是一整块不同的东西(一个面板)时几票分散,谁也不代表「这个」,按没认出处理,由调用方走坐标兜底
public enum LassoVoting {
    public struct Tally<Element: Hashable>: Equatable {
        public let element: Element
        public let votes: Int
    }

    public struct Outcome<Element: Hashable> {
        /// 认出的那个;并列或一票都没有是 nil
        public let winner: Element?
        /// 落点:胜出元素那几票的重心;没认出是 `fallback`
        public let anchor: CGPoint
        /// 各元素的票数,多的在前(并列的按先查到的在前)
        public let tally: [Tally<Element>]
    }

    public static func resolve<Element: Hashable>(
        samples: [CGPoint], fallback: CGPoint, shouldStop: () -> Bool, probe: (CGPoint) -> Element?
    ) -> Outcome<Element> {
        var hits: [Element: [CGPoint]] = [:]
        var order: [Element] = []
        for sample in samples {
            if shouldStop() { break }
            guard let element = probe(sample) else { continue }
            if hits[element] == nil { order.append(element) }
            hits[element, default: []].append(sample)
        }
        let tally = order.map { Tally(element: $0, votes: hits[$0]?.count ?? 0) }
        // 多的在前;并列的按先查到的在前
        let ranked = tally.indices.sorted { lhs, rhs in
            tally[lhs].votes != tally[rhs].votes ? tally[lhs].votes > tally[rhs].votes : lhs < rhs
        }.map { tally[$0] }
        let outright = ranked.count == 1 || (ranked.count > 1 && ranked[0].votes > ranked[1].votes)
        let winner = outright ? ranked.first?.element : nil
        return Outcome(winner: winner, anchor: winner.flatMap { LassoSampling.centroid(of: hits[$0] ?? []) } ?? fallback, tally: ranked)
    }
}
