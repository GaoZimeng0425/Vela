import AppKit
import Testing
@testable import Vela

/// 一段滚动动画每一拍摆到哪儿(GlidePath,纯逻辑);真窗口里的样子在 ChatWindowMotionTests
@Suite("滚动动画的账", .timeLimit(.minutes(1)))
struct ScrollGlideTests {
    /// 走一拍,按交回的偏移摆好;交回摆到的偏移
    private func walk(_ path: inout GlidePath, from offset: CGFloat, to target: CGFloat, content: CGFloat = 2000,
                      progress: CGFloat) -> CGFloat {
        guard case .move(let next) = path.step(offset: offset, target: target, content: content, viewport: 400, progress: progress) else {
            Issue.record("不该认成用户接手")
            return offset
        }
        path.moved(to: next, content: content, viewport: 400)
        return next
    }

    @Test("目标不动:按进度走,走完正好到")
    func followsProgress() {
        var path = GlidePath()
        let half = walk(&path, from: 1000, to: 1200, progress: 0.5)
        #expect(half == 1100)
        #expect(walk(&path, from: half, to: 1200, progress: 0.75) == 1150)
        #expect(walk(&path, from: 1150, to: 1200, progress: 1) == 1200)
    }

    @Test("走到一半目标变远:从当下接着走向新目标,只往前")
    func retargets() {
        var path = GlidePath()
        let half = walk(&path, from: 1000, to: 1200, progress: 0.5)
        let next = walk(&path, from: half, to: 1300, content: 2100, progress: 0.75)
        #expect(next == 1200)
        #expect(walk(&path, from: next, to: 1300, content: 2100, progress: 1) == 1300)
    }

    @Test("离得太远:第一拍就到离最末一屏内")
    func jumpsCloseFirst() {
        var path = GlidePath()
        #expect(walk(&path, from: 0, to: 1600, progress: 0) == 1200)
    }

    @Test("往上走也一样:离得太远,第一拍就到离终点一屏内")
    func jumpsCloseFirstGoingUp() {
        var path = GlidePath()
        #expect(walk(&path, from: 5000, to: 100, content: 6000, progress: 0) == 500)
    }

    @Test("偏移被往上挪了:是用户;内容高或可视范围同时变了的那一拍是系统在改估值,不算")
    func detectsTheUser() {
        var path = GlidePath()
        _ = walk(&path, from: 1000, to: 1200, progress: 0.5)
        var system = path
        #expect(system.step(offset: 1060, target: 1200, content: 1960, viewport: 400, progress: 0.6) != .userTookOver(from: 1100))
        #expect(path.step(offset: 1060, target: 1200, content: 2000, viewport: 400, progress: 0.6) == .userTookOver(from: 1100))
    }

    @Test("惯性余拍带着偏移往回:不算用户,接着往最末走")
    func carriedMovementIsNotTheUser() {
        var path = GlidePath()
        _ = walk(&path, from: 1000, to: 1200, progress: 0.5)
        #expect(path.step(offset: 1060, target: 1200, content: 2000, viewport: 400, progress: 0.75, carried: true) == .move(1130))
    }

    @Test("滚轮事件算不算接手:往回新拨的一下算(手势开头与中途、普通滚轮);往最末拨与动画同向、不算;惯性余拍吞掉;手势收尾、横滑、列表以外的不管")
    func wheelVerdicts() {
        func verdict(_ phase: NSEvent.Phase = [], momentum: NSEvent.Phase = [], x: CGFloat = 0, y: CGFloat, onList: Bool = true) -> WheelInput.Verdict {
            WheelInput(phase: phase, momentum: momentum, deltaX: x, deltaY: y, onList: onList).verdict
        }
        for y: CGFloat in [20, -20] {
            let flick: WheelInput.Verdict = y > 0 ? .takeOver : .ignore
            #expect(verdict(y: y) == flick)
            #expect(verdict(.began, y: y) == flick)
            #expect(verdict(.changed, y: y) == flick)
            #expect(verdict(momentum: .began, y: y) == .swallow)
            #expect(verdict(momentum: .changed, y: y) == .swallow)
            #expect(verdict(momentum: .ended, y: y) == .swallow)
            for tail: NSEvent.Phase in [.ended, .cancelled, .stationary, .mayBegin] { #expect(verdict(tail, y: y) == .ignore) }
            #expect(verdict(x: 30, y: y) == .ignore)
            #expect(verdict(momentum: .changed, x: 30, y: y) == .ignore)
            #expect(verdict(y: y, onList: false) == .ignore)
            #expect(verdict(momentum: .changed, y: y, onList: false) == .ignore)
        }
        #expect(verdict(.began, y: 0) == .ignore)
    }
}
