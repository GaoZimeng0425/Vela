import AppKit
import QuartzCore

/// 滚动动画的节拍来源。换得掉:测试喂假的节拍
@MainActor
protocol GlideClock: AnyObject {
    /// 开始打拍,每拍带着这一拍的时刻(秒,单调递增)。`view` 是跟着它所在屏幕的刷新走的那个视图
    func start(on view: NSView, tick: @escaping @MainActor (TimeInterval) -> Void)
    /// 停:之后不再有节拍
    func stop()
}

/// 跟着屏幕刷新走(`NSView.displayLink`:窗口挪到别的屏、刷新率变了它自己跟);屏幕睡着、窗口没上屏时它不回调,
/// 静默超过 `silence` 就换成定时器,不让列表停在半路
@MainActor
final class DisplayLinkClock: NSObject, GlideClock {
    static let silence: Duration = .milliseconds(50)
    /// 退回定时器之后多久一拍
    private static let beat: Duration = .milliseconds(8)
    /// 一段路几百毫秒;到这个时限还没被叫停就自己停
    private static let lifetime: Duration = .seconds(30)

    private var link: CADisplayLink?
    private var watch: Task<Void, Never>?
    private var tick: (@MainActor (TimeInterval) -> Void)?
    private var heard = false

    func start(on view: NSView, tick: @escaping @MainActor (TimeInterval) -> Void) {
        stop()
        self.tick = tick
        let link = view.displayLink(target: self, selector: #selector(refreshed(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
        let deadline = ContinuousClock.now + Self.lifetime
        watch = Task { @MainActor [weak self] in
            while !Task.isCancelled, ContinuousClock.now < deadline {
                guard let pause = self?.pause else { return }
                try? await Task.sleep(for: pause, tolerance: .zero)
                guard !Task.isCancelled else { return }
                self?.woke()
            }
            self?.stop()
        }
    }

    func stop() {
        link?.invalidate() // 链接强持有它的目标,不作废就一直在
        link = nil
        watch?.cancel()
        watch = nil
        tick = nil
    }

    private var pause: Duration { link == nil ? Self.beat : Self.silence }

    /// 睡醒一次:还挂着链接就看它这一段回调过没有,没有就撤掉;已经撤掉了就自己打一拍
    private func woke() {
        guard let link else {
            tick?(CACurrentMediaTime())
            return
        }
        if !heard {
            link.invalidate()
            self.link = nil
        }
        heard = false
    }

    @objc private func refreshed(_ link: CADisplayLink) {
        heard = true
        tick?(link.targetTimestamp)
    }
}
