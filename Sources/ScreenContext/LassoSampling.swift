import CoreGraphics
import Foundation

/// 圈选(ADR-0019 第 4 条;2026-12-29 第三轮真机反馈起只取图、不认元素,元素交给之后的选择器)。
/// 这里是不碰 AX 的纯几何:环的重心与外接矩形(取图的范围)
public enum LassoSampling {
    /// 两个点离得比这近算同一个(笔画起收笔常落在同一处)
    private static let samePoint: CGFloat = 1

    /// 各点的平均;没有点是 nil
    public static func centroid(of points: [CGPoint]) -> CGPoint? {
        guard !points.isEmpty else { return nil }
        let sum = points.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        return CGPoint(x: sum.x / CGFloat(points.count), y: sum.y / CGFloat(points.count))
    }

    /// 环的外接矩形;没有点是 nil
    public static func boundingRect(of loop: [CGPoint]) -> CGRect? {
        let loop = folded(loop)
        guard !loop.isEmpty else { return nil }
        return loop.reduce(CGRect.null) { $0.union(CGRect(x: $1.x, y: $1.y, width: 0, height: 0)) }
    }

    /// 圈选取图的范围:环的外接矩形;比最小尺寸还小(随手一勾)以重心为中心撑到最小见方
    public static func cropRect(of loop: [CGPoint], minimum: CGFloat = 64) -> CGRect? {
        guard let box = boundingRect(of: loop) else { return nil }
        guard box.width < minimum || box.height < minimum else { return box }
        let center = centroid(of: loop) ?? CGPoint(x: box.midX, y: box.midY)
        return CGRect(x: center.x - minimum / 2, y: center.y - minimum / 2, width: minimum, height: minimum)
    }

    /// 去掉挨着的重复点与首尾重复的点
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
}
