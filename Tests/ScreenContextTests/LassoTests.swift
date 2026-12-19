import CoreGraphics
import Testing
@testable import ScreenContext

/// 圈选(ADR-0019 第 4 条):环内多点采样、多数投票——不碰 AX 的两段
@Suite("Lasso", .timeLimit(.minutes(1)))
struct LassoTests {
    private func square(_ x: CGFloat, _ y: CGFloat, _ side: CGFloat) -> [CGPoint] {
        [CGPoint(x: x, y: y), CGPoint(x: x + side, y: y), CGPoint(x: x + side, y: y + side), CGPoint(x: x, y: y + side)]
    }

    @Test("采样点都在环里:先重心,再是网格上落在环里的,离重心近的在前;不超过上限")
    func samplesInside() {
        let loop = square(0, 0, 300)
        let samples = LassoSampling.points(inside: loop)
        #expect(samples.count == LassoSampling.defaultLimit)
        #expect(samples.first == CGPoint(x: 150, y: 150))
        #expect(samples.allSatisfy { LassoSampling.contains($0, loop: loop) })

        // L 形:切掉的那一角(右下 150×150)里不取点
        let elle: [CGPoint] = [CGPoint(x: 0, y: 0), CGPoint(x: 150, y: 0), CGPoint(x: 150, y: 150), CGPoint(x: 300, y: 150),
                               CGPoint(x: 300, y: 300), CGPoint(x: 0, y: 300)]
        let inside = LassoSampling.points(inside: elle)
        #expect(!inside.isEmpty)
        #expect(inside.allSatisfy { LassoSampling.contains($0, loop: elle) })
        #expect(inside.allSatisfy { !($0.x > 150 && $0.y < 150) })

        #expect(LassoSampling.points(inside: square(0, 0, 300), limit: 3).count == 3)
    }

    @Test("点在不在环里:一个点的笔画只认那一点附近,两个点的认线段附近;首尾重复的点不算")
    func contains() {
        #expect(LassoSampling.contains(CGPoint(x: 10.5, y: 10.2), loop: [CGPoint(x: 10, y: 10)]))
        #expect(!LassoSampling.contains(CGPoint(x: 12, y: 10), loop: [CGPoint(x: 10, y: 10)]))
        let line = [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0), CGPoint(x: 0, y: 0)]
        #expect(LassoSampling.contains(CGPoint(x: 50, y: 0.5), loop: line))
        #expect(!LassoSampling.contains(CGPoint(x: 50, y: 5), loop: line))
        let loop = square(0, 0, 100) + [CGPoint(x: 0, y: 0)]
        #expect(LassoSampling.contains(CGPoint(x: 50, y: 50), loop: loop))
        #expect(!LassoSampling.contains(CGPoint(x: 150, y: 50), loop: loop))
        #expect(!LassoSampling.contains(CGPoint(x: 5, y: 5), loop: []))
    }

    @Test("一笔只有一个点、没有点:采样就是它、或什么都没有;重心是各点的平均")
    func degenerate() {
        let only = CGPoint(x: 7, y: 9)
        #expect(LassoSampling.points(inside: [only, only]) == [only])
        #expect(LassoSampling.points(inside: []).isEmpty)
        #expect(LassoSampling.centroid(of: []) == nil)
        #expect(LassoSampling.centroid(of: square(0, 0, 10)) == CGPoint(x: 5, y: 5))
    }

    @Test("投票:票数最多的要严格多于第二名才算认出;并列、一票都没有算没认出;预算用完就不再查")
    func voting() {
        enum Thing: Hashable { case a, b }
        let a = [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 2, y: 0)]
        let b = [CGPoint(x: 10, y: 0), CGPoint(x: 11, y: 0)]
        var table: [CGPoint: Thing] = [:]
        a.forEach { table[$0] = .a }
        b.forEach { table[$0] = .b }
        let miss = CGPoint(x: 99, y: 99)  // 什么都查不到的点

        let won = LassoVoting.resolve(samples: a + b + [miss], fallback: .zero, shouldStop: { false }) { table[$0] }
        #expect(won.winner == .a && won.anchor == CGPoint(x: 1, y: 0))
        #expect(won.tally == [.init(element: Thing.a, votes: 3), .init(element: Thing.b, votes: 2)])

        let tied = LassoVoting.resolve(samples: [a[0], a[1], b[0], b[1]], fallback: CGPoint(x: 77, y: 77), shouldStop: { false }) { table[$0] }
        #expect(tied.winner == nil && tied.anchor == CGPoint(x: 77, y: 77) && tied.tally.map(\.votes) == [2, 2])

        let alone = LassoVoting.resolve(samples: b, fallback: .zero, shouldStop: { false }) { table[$0] }
        #expect(alone.winner == .b && alone.anchor == CGPoint(x: 10.5, y: 0))

        let none = LassoVoting.resolve(samples: [miss], fallback: CGPoint(x: 5, y: 5), shouldStop: { false }) { _ -> Thing? in nil }
        #expect(none.winner == nil && none.tally.isEmpty && none.anchor == CGPoint(x: 5, y: 5))

        var probed = 0
        let stopped = LassoVoting.resolve(samples: a, fallback: .zero, shouldStop: { probed >= 2 }) { (_: CGPoint) -> Thing? in
            probed += 1
            return .a
        }
        #expect(stopped.winner == .a && probed == 2 && stopped.tally.first?.votes == 2)
    }
}
