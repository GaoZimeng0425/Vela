import CoreGraphics
import Foundation
import ScreenContext
import Session

/// 一个手势查出来的结果:认出的元素(没认出是 nil)与代表这一处指点的屏幕点;截图手势带取到的范围与那张图
struct ResolvedPointing: Equatable, Sendable {
    var target: PointedElement?
    var point: CGPoint
    /// 截图:取到的屏幕范围(屏幕点;nil = 范围没定下来)
    var region: CGRect?
    /// 截图:截出的区域图(nil = 没截到)
    var imageJPEG: Data?
}

/// Agent 收音期间的指点(ADR-0019 P2)的调度,`PointingCollecting` 的实现:收音开始就浮出工具栏与覆盖窗、
/// 让工具键开始响应;手势做完一个查一个(各带预算、在后台线程),认出的在屏上留记号;
/// 收音结束卸下一切,把这一场攒下的指点按先后交出去。
/// 这一场的指点钉住的元素,交出去之前归这里管:没交出去(作废、没听到内容)当场放掉
@MainActor
final class PointingController: PointingCollecting {
    /// 怎么把手势变成指点、钉住的元素归谁放(组装根给:去 `AXSnapshotter` 里查,放掉走 `PointingPins`)
    struct Resolver {
        /// 这一场第一处指点之前:放掉上一句钉住的元素,给出这一场的指点代号(查找落表时比对,作废排队中的旧结果)
        var prepare: @MainActor () -> UInt64
        /// 放掉这一场钉住的(这一场的指点没随话交出去时)
        var discard: @MainActor () -> Void
        /// 查元素并钉住。同步 AX IPC 由它自己挪到后台线程;各带预算
        var resolve: @Sendable (PointingGesture, UInt64) async -> ResolvedPointing
    }

    private let surface: any PointingSurfacing
    private let keys: any PointingKeySourcing
    private let resolver: Resolver
    /// 指点截的区域图放哪(ADR-0019 P3;nil = 没接,截图只进消息):话交出去才交给它,下一次屏幕观察带上
    private let screenshots: PointingScreenshots?
    private var loader = PointingLoader()
    /// 收音进行中:手势、工具键、工具栏才起作用
    private var active = false
    /// 还在收这一场的指点(`finish` 等在途的查找时仍是 true;`cancel` 之后是 false)
    private var collecting = false
    /// 这一场的指点代号;第一处指点之前取
    private var generation: UInt64?
    /// 这一场钉住了元素、还没交出去:归这里放
    private var ownsPins = false
    private var ordinal = 0
    private var inputs: [(order: Int, input: PointingInput)] = []
    private var pending: [Task<Void, Never>] = []
    /// 开到第几场了:在途的查找只认它出发时的那一场
    private var session = 0

    init(surface: any PointingSurfacing, keys: any PointingKeySourcing, resolver: Resolver, screenshots: PointingScreenshots? = nil) {
        self.surface = surface
        self.keys = keys
        self.resolver = resolver
        self.screenshots = screenshots
        surface.onGestureBegan = { [weak self] in self?.gestureBegan() }
        surface.onGesture = { [weak self] in self?.gestureDone($0) }
        surface.onToolbarTap = { [weak self] in self?.toolbarTapped($0) }
        keys.onDown = { [weak self] in self?.keyDown($0) }
        keys.onUp = { [weak self] in self?.keyUp($0) }
    }

    // MARK: - PointingCollecting

    func begin() async {
        active = true
        collecting = true
        session += 1
        loader.reset()
        generation = nil
        ownsPins = false
        ordinal = 0
        inputs = []
        screenshots?.clear()  // 上一场的图没人取(没引发观察):清掉,不带进这一场
        surface.begin()
        keys.setActive(true)
    }

    func finish() async -> [PointingInput] {
        guard active else { return [] }
        active = false
        loader.reset()
        surface.cancelGesture()  // 先作废在飞的那一笔,再卸装填
        surface.setLoaded(nil)
        surface.end()
        keys.setActive(false)
        // 在途的查找各带预算;等它们落定,这一场的指点才齐
        let waiting = pending
        pending = []
        for task in waiting { await task.value }
        collecting = false
        return inputs.sorted { $0.order < $1.order }.map(\.input)
    }

    func cancel() async {
        guard active else { return }
        active = false
        collecting = false
        loader.reset()
        surface.cancelGesture()  // 先作废在飞的那一笔,再卸装填
        surface.setLoaded(nil)
        surface.end()
        keys.setActive(false)
        pending = []  // 在途的查找结果到了也不再收(collecting 已是 false)
        dropPins()
    }

    func settle(handedOver: Bool) async {
        if handedOver {
            // 截的区域图这时候才交给传感器(ADR-0019 P3):图必须是手势那一刻的屏幕,所以取图在手势那步做,
            // 交出去等这一场跟着话交出去——收音里在跑的别的任务不会把图吃到它们自己的观察里。
            // 观察只带得下一张,交最后截的一张,其余的坐标都在「用户指了」里
            if let jpeg = inputs.sorted(by: { $0.order < $1.order }).compactMap(\.input.imageJPEG).last {
                screenshots?.publish(jpeg)
            }
        } else {
            dropPins()
        }
        ownsPins = false
    }

    // MARK: - Esc

    /// Esc:装填着就先卸下、不打断这一句(ADR-0019「手势完成或 Esc → 卸下」;停是再按一次的事)。
    /// 没装填返回 false,调用方照旧当成停
    @discardableResult
    func unloadIfLoaded() -> Bool {
        guard active, loader.loaded != nil else { return false }
        loader.unloadAll()
        surface.cancelGesture()  // 先作废在飞的那一笔,再卸装填
        apply()
        return true
    }

    // MARK: - 装填的两路

    private func toolbarTapped(_ tool: PointingTool) {
        guard active else { return }
        loader.toolbarTapped(tool)
        apply()
    }

    private func keyDown(_ tool: PointingTool) {
        guard active else { return }
        loader.keyDown(tool)
        apply()
    }

    private func keyUp(_ tool: PointingTool) {
        guard active else { return }
        loader.keyUp(tool)
        apply()
    }

    private func apply() {
        surface.setLoaded(loader.loaded?.tool)
    }

    // MARK: - 手势

    private func gestureBegan() {
        // 没装填却按下了(到不了这里;真到了就作废它,别留一个没人收的手势)
        guard active, loader.gestureBegan() else {
            surface.cancelGesture()
            return
        }
    }

    private func gestureDone(_ gesture: PointingGesture) {
        guard active, loader.gesturing else { return }
        loader.gestureEnded(with: gesture.tool)
        apply()
        guard collecting else { return }
        ordinal += 1
        let order = ordinal
        surface.show(marker: PointingMarker(ordinal: order, gesture: gesture, target: nil))
        if !ownsPins {
            ownsPins = true
            generation = resolver.prepare()
        }
        let generation = generation ?? 0
        let session = session
        pending.append(Task {
            let resolved = await resolver.resolve(gesture, generation)
            self.settled(order, gesture, resolved, from: session)
        })
    }

    private func settled(_ order: Int, _ gesture: PointingGesture, _ resolved: ResolvedPointing, from session: Int) {
        // 作废的那一场、或已经换了场:结果到了也不收(窗口已经收走,记号也不放)
        guard collecting, session == self.session else { return }
        inputs.append((order, PointingInput(tool: gesture.tool, point: resolved.point, target: resolved.target,
                                            region: resolved.region, imageJPEG: resolved.imageJPEG)))
        surface.show(marker: PointingMarker(ordinal: order, gesture: gesture, target: resolved.target))
    }

    private func dropPins() {
        guard ownsPins else { return }
        ownsPins = false
        resolver.discard()
    }
}

extension PointingController.Resolver {
    /// 组装根用:查元素走 `AXSnapshotter`(同步 AX IPC,挪到后台线程跑);截图走取图路(`captureRegion`,
    /// look 同一条截图路:排除自家窗口的整幅里裁出范围);放掉上一句钉住的走 `releasePrevious`,
    /// 这一场没交出去要放掉的走 `drop`
    static func live(snapshotter: AXSnapshotter, releasePrevious: @escaping @MainActor () -> Void,
                     drop: @escaping @MainActor () -> Void,
                     captureRegion: @escaping @Sendable (_ rect: CGRect) async -> Data?) -> PointingController.Resolver {
        .init(
            prepare: {
                releasePrevious()
                return snapshotter.currentPointingGeneration
            },
            discard: drop,
            resolve: { gesture, generation in
                switch gesture {
                case .screenshot, .screenshotWindow:
                    // 截图不查元素:点窗口的范围用窗口清单(CG 窗口坐标与手势同系),点不到窗口回整屏
                    return await PointingResolving.resolveScreenshot(
                        gesture,
                        windowBounds: { LivePointHitTest.topmostForeignWindowBounds(at: $0) },
                        displayFrame: { DisplayFrames.frame(containing: $0) },
                        capture: captureRegion)
                case .pin, .lasso:
                    return await Task.detached { PointingResolving.resolve(gesture, generation: generation, with: snapshotter) }.value
                }
            })
    }
}

/// 手势 → 元素(ADR-0019 第 1、4 条):图钉查那一点,落点就是它;圈选环内采样投票,落点是胜出元素那几票的重心、
/// 没认出是环的重心。两种都只钉认出的那个;没认出的按坐标兜底。截图不查元素,走 `resolveScreenshot` 取图
enum PointingResolving {
    static func resolve(_ gesture: PointingGesture, generation: UInt64, with snapshotter: AXSnapshotter) -> ResolvedPointing {
        switch gesture {
        case .pin(let point):
            return ResolvedPointing(target: snapshotter.resolvePoint(point, generation: generation), point: point)
        case .lasso(let loop):
            let found = snapshotter.resolveLasso(loop, generation: generation)
            return ResolvedPointing(target: found.winner, point: found.anchor)
        case .screenshot, .screenshotWindow:
            return ResolvedPointing(target: nil, point: gesture.anchor)  // `.live` 已把截图分流,这里到不了
        }
    }

    /// 截图手势 → 取图(ADR-0019 决策 4,= 用户主动的 look):拖矩形取那一块;单击取点下窗口的整窗,
    /// 点不到窗口取整屏。范围定不下来或截不出来都如实返回(消息里写「截图没截到」),不钉元素、不查 ref
    static func resolveScreenshot(
        _ gesture: PointingGesture,
        windowBounds: @Sendable (_ point: CGPoint) -> CGRect?,
        displayFrame: @Sendable (_ point: CGPoint) -> CGRect?,
        capture: @Sendable (_ rect: CGRect) async -> Data?
    ) async -> ResolvedPointing {
        let point: CGPoint
        let rect: CGRect?
        switch gesture {
        case .screenshot(let dragged):
            point = CGPoint(x: dragged.maxX, y: dragged.maxY)
            rect = dragged
        case .screenshotWindow(let tapped):
            point = tapped
            rect = windowBounds(tapped) ?? displayFrame(tapped)
        case .pin, .lasso:
            return ResolvedPointing(target: nil, point: gesture.anchor)  // 只有截图手势会到这里
        }
        guard let rect else { return ResolvedPointing(target: nil, point: point) }
        guard let jpeg = await capture(rect) else {
            return ResolvedPointing(target: nil, point: point, region: rect)  // 范围定下了、图没截出来
        }
        return ResolvedPointing(target: nil, point: point, region: rect, imageJPEG: jpeg)
    }
}
