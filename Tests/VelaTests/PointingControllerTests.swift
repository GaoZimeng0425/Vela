import CoreGraphics
import Foundation
import ScreenContext
import Session
import Testing
import TestWaits
@testable import Vela

/// 收音期间的指点(ADR-0019 P2)的调度:开、收、作废;手势 → 查 → 记号;钉住的元素归谁放。
/// 覆盖窗、工具栏与工具键用假件
@MainActor
@Suite("PointingController", .timeLimit(.minutes(1)))
struct PointingControllerTests {
    /// 代替覆盖窗与工具栏
    final class Surface: PointingSurfacing {
        var onGesture: (@MainActor (PointingGesture) -> Void)?
        var onGestureBegan: (@MainActor () -> Void)?
        var onToolbarTap: (@MainActor (PointingTool) -> Void)?
        var log: [String] = []
        var markers: [PointingMarker] = []

        func begin() { log.append("begin") }
        func end() { log.append("end") }
        func setLoaded(_ tool: PointingTool?) { log.append("loaded=\(tool?.number ?? 0)") }  // 0 = 没装填
        func show(marker: PointingMarker) { markers.append(marker) }
        func cancelGesture() { log.append("cancelGesture") }

        var loadedLog: [String] { log.filter { $0.hasPrefix("loaded=") } }
    }

    final class Keys: PointingKeySourcing {
        var onDown: (@MainActor (PointingTool) -> Void)?
        var onUp: (@MainActor (PointingTool) -> Void)?
        var log: [String] = []

        func install() {}
        func setActive(_ active: Bool) { log.append(active ? "keys.on" : "keys.off") }
    }

    /// 组装根那头的计数:放掉上一句几次、放掉这一场几次、查找回来了几次
    @MainActor
    final class Probes {
        var prepared = 0
        var discarded = 0
        private(set) var resolved = 0

        func noteResolved() { resolved += 1 }
    }

    /// 测试侧引用盒子(闭包要往里写,得有引用语义);@Sendable 闭包也够得着,所以是 actor
    actor Counter {
        private var nth = 0
        func nextJPEG() -> Data {
            nth += 1
            return Data([UInt8(nth)])
        }
    }

    /// 假取图路记下的范围(前到后)
    actor RectLog {
        private var rects: [CGRect] = []
        func record(_ rect: CGRect) { rects.append(rect) }
        var last: CGRect? { rects.last }
    }

    /// 可控闸门:让「查元素」停住,好确认结束、作废时它在等什么
    actor Gate {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var watchers: [CheckedContinuation<Void, Never>] = []
        private var isOpen = false

        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
                watchers.forEach { $0.resume() }
                watchers = []
            }
        }

        /// 等到有人真的停在 `wait` 上(带上限:等不到当场报红,不挂死)
        func waitUntilWaiting() async {
            await TestWaits.value(Task { await self.waitUntilWaitingUnbounded() })
        }

        private func waitUntilWaitingUnbounded() async {
            guard waiters.isEmpty else { return }
            await withCheckedContinuation { watchers.append($0) }
        }

        func open() {
            isOpen = true
            waiters.forEach { $0.resume() }
            waiters = []
        }
    }

    private let delete = PointedElement(ref: "e1", role: "AXButton", label: "删除", appName: "备忘录")
    private let at = CGPoint(x: 100, y: 200)
    private let loop = [CGPoint(x: 0, y: 0), CGPoint(x: 40, y: 0), CGPoint(x: 40, y: 40), CGPoint(x: 0, y: 40)]

    private func make(_ surface: Surface = Surface(), _ keys: Keys = Keys(), probes: Probes = Probes(),
                      screenshots: PointingScreenshots? = nil,
                      resolve: @escaping @Sendable (PointingGesture) async -> ResolvedPointing = { await Self.resolved($0) })
        -> PointingController {
        PointingController(surface: surface, keys: keys, resolver: .init(
            prepare: {
                probes.prepared += 1
                return 7
            },
            discard: { probes.discarded += 1 },
            resolve: { gesture, _ in await resolve(gesture) }),
            screenshots: screenshots)
    }

    /// 图钉认出「删除」、落点就是那一点;圈选认不出、落点是环的重心
    private static func resolved(_ gesture: PointingGesture) -> ResolvedPointing {
        switch gesture {
        case .pin(let point): ResolvedPointing(target: PointedElement(ref: "e1", role: "AXButton", label: "删除", appName: "备忘录"), point: point)
        case .lasso(let loop): ResolvedPointing(target: nil, point: LassoSampling.centroid(of: loop) ?? .zero)
        case .screenshot, .screenshotWindow: ResolvedPointing(target: nil, point: gesture.anchor)
        }
    }

    @Test("收音开始:浮出、工具键启用,没装填。结束:卸下、作废手势、收起、停用;没指点就交空的")
    func beginAndFinish() async {
        let surface = Surface()
        let keys = Keys()
        let controller = make(surface, keys)
        await controller.begin()
        #expect(surface.log == ["begin"] && keys.log == ["keys.on"])
        let inputs = await controller.finish()
        #expect(inputs.isEmpty)
        #expect(surface.log == ["begin", "cancelGesture", "loaded=0", "end"])  // 先作废手势,再卸装填
        #expect(keys.log == ["keys.on", "keys.off"])
        // 没开的时候收、作废:什么都不做
        let idle = Surface()
        let idleKeys = Keys()
        let idleController = make(idle, idleKeys)
        #expect(await idleController.finish().isEmpty)
        await idleController.cancel()
        #expect(idle.log.isEmpty && idleKeys.log.isEmpty)
    }

    @Test("手势做完一个查一个,按先后交出去;一场只在第一处之前放掉上一句、取一次代号;交出去后钉住的元素归组装层")
    func collectsInOrder() async {
        let surface = Surface()
        let keys = Keys()
        let probes = Probes()
        let controller = make(surface, keys, probes: probes)
        await controller.begin()
        keys.onDown?(.pin)
        surface.onGestureBegan?()
        surface.onGesture?(.pin(at))
        await TestWaits.untilOnMain { surface.markers.count == 2 }  // 第一处认出来了:记号换上带元素的
        keys.onUp?(.pin)
        surface.onToolbarTap?(.lasso)
        surface.onGestureBegan?()
        surface.onGesture?(.lasso(loop))
        let inputs = await controller.finish()
        #expect(inputs == [PointingInput(tool: .pin, point: at, target: delete),
                           PointingInput(tool: .lasso, point: CGPoint(x: 20, y: 20), target: nil)])
        #expect(probes.prepared == 1 && probes.discarded == 0)
        // 记号:做完先放一个没认出的,认出后换上
        #expect(surface.markers.map(\.ordinal) == [1, 1, 2, 2])
        #expect(surface.markers.map { $0.target != nil } == [false, true, false, false])
        // 按住工具键 → 图钉做完还装填着 → 松键卸下 → 工具栏点圈选 → 画完自动卸下 → 结束
        #expect(surface.loadedLog == ["loaded=1", "loaded=1", "loaded=0", "loaded=2", "loaded=0", "loaded=0"])
        await controller.settle(handedOver: true)
        #expect(probes.discarded == 0)
    }

    @Test("没装填时按下不算手势:当场作废;收音外的点击、按键、手势都不理")
    func ignoresWhenUnloadedOrIdle() async {
        let surface = Surface()
        let keys = Keys()
        let controller = make(surface, keys)
        surface.onGestureBegan?()
        surface.onToolbarTap?(.pin)
        keys.onDown?(.lasso)
        surface.onGesture?(.pin(at))
        #expect(surface.log == ["cancelGesture"] && surface.markers.isEmpty && keys.log.isEmpty)

        await controller.begin()
        surface.log = []
        surface.onGestureBegan?()  // 收音中,但没装填
        #expect(surface.log == ["cancelGesture"])
        surface.onGesture?(.pin(at))  // 没开始过的手势
        #expect(surface.markers.isEmpty)
        _ = await controller.finish()
    }

    @Test("Esc:装填着就先卸下、算处理过;没装填不算,照旧是停")
    func escapeUnloadsFirst() async {
        let surface = Surface()
        let controller = make(surface)
        await controller.begin()
        #expect(!controller.unloadIfLoaded())
        surface.onToolbarTap?(.lasso)
        #expect(controller.unloadIfLoaded())
        #expect(surface.loadedLog == ["loaded=2", "loaded=0"])
        #expect(!controller.unloadIfLoaded())
        _ = await controller.finish()
        #expect(!controller.unloadIfLoaded())  // 收音外
    }

    @Test("按住工具键画圈、画到一半松了键:不作废这一笔,它照做完交上去;做完才卸")
    func gestureSurvivesKeyRelease() async {
        let surface = Surface()
        let keys = Keys()
        let controller = make(surface, keys)
        await controller.begin()
        keys.onDown?(.lasso)
        surface.onGestureBegan?()
        keys.onUp?(.lasso)  // 画到一半
        #expect(surface.log == ["begin", "loaded=2", "loaded=0"])
        surface.onGesture?(.lasso(loop))
        #expect(await controller.finish() == [PointingInput(tool: .lasso, point: CGPoint(x: 20, y: 20), target: nil)])
    }

    @Test("会话结束时工具键还按着:归零、不带到下一场;下一场里它才松开也不算数")
    func heldKeyDoesNotLeakIntoNextSession() async {
        let surface = Surface()
        let keys = Keys()
        let controller = make(surface, keys)
        await controller.begin()
        keys.onDown?(.pin)
        #expect(surface.loadedLog == ["loaded=1"])
        _ = await controller.finish()
        await controller.begin()
        keys.onUp?(.pin)
        #expect(surface.loadedLog == ["loaded=1", "loaded=0", "loaded=0"])
        keys.onDown?(.lasso)
        #expect(surface.loadedLog.last == "loaded=2")
        _ = await controller.finish()
    }

    @Test("作废的那一场:不交,钉住的元素当场放掉;晚到的查找结果不收")
    func cancelledDropsPins() async {
        let gate = Gate()
        let surface = Surface()
        let probes = Probes()
        let controller = make(surface, probes: probes) { _ in
            await gate.wait()
            await probes.noteResolved()
            return ResolvedPointing(target: nil, point: .zero)
        }
        await controller.begin()
        surface.onToolbarTap?(.pin)
        surface.onGestureBegan?()
        surface.onGesture?(.pin(at))
        await controller.cancel()
        #expect(probes.discarded == 1 && surface.markers.count == 1)
        await gate.open()
        await TestWaits.untilOnMain { probes.resolved >= 1 }
        for _ in 0..<20 { await Task.yield() }  // 查找回来之后控制器那一拍
        #expect(surface.markers.count == 1)
    }

    @Test("收下了指点却没交出去(没听到内容):钉住的元素放掉,一场只放一次;没指过的什么都不用放")
    func notHandedOverDropsPins() async {
        let surface = Surface()
        let probes = Probes()
        let controller = make(surface, probes: probes)
        await controller.begin()
        surface.onToolbarTap?(.pin)
        surface.onGestureBegan?()
        surface.onGesture?(.pin(at))
        _ = await controller.finish()
        await controller.settle(handedOver: false)
        #expect(probes.discarded == 1)
        await controller.settle(handedOver: false)
        #expect(probes.discarded == 1)

        await controller.begin()
        _ = await controller.finish()
        await controller.settle(handedOver: false)
        #expect(probes.discarded == 1)
    }

    @Test("结束时要等在途的查找:指了就松手,这一处也交得上")
    func finishWaitsForInFlight() async {
        let gate = Gate()
        let surface = Surface()
        let controller = make(surface) { gesture in
            await gate.wait()
            return await Self.resolved(gesture)
        }
        await controller.begin()
        surface.onToolbarTap?(.pin)
        surface.onGestureBegan?()
        surface.onGesture?(.pin(at))
        let finishing = Task { await controller.finish() }
        await gate.waitUntilWaiting()
        await gate.open()
        let inputs = await TestWaits.value(finishing)  // 不等在途的、或等不完:当场报红,不挂死
        #expect(inputs == [PointingInput(tool: .pin, point: at, target: delete)])
        #expect(surface.log.last == "end")
    }

    // MARK: - 截图(ADR-0019 P3)

    private let region = CGRect(x: 100, y: 200, width: 300, height: 150)
    private let jpeg = Data([9, 9, 9])

    @Test("截图手势:范围与那张图随输入交出去;话交出去了(settle)才把最后一张给传感器")
    func screenshotHandOver() async {
        let surface = Surface()
        let shots = PointingScreenshots()
        let controller = make(surface, screenshots: shots) { gesture in
            ResolvedPointing(target: nil, point: gesture.anchor, region: self.region, imageJPEG: self.jpeg)
        }
        await controller.begin()
        surface.onToolbarTap?(.screenshot)
        surface.onGestureBegan?()
        surface.onGesture?(.screenshot(region))
        #expect(shots.take() == nil)  // 还没交出去:传感器取不到
        let inputs = await controller.finish()
        #expect(inputs == [PointingInput(tool: .screenshot, point: CGPoint(x: 400, y: 350),
                                         target: nil, region: region, imageJPEG: jpeg)])
        #expect(shots.take() == nil)  // finish 不交,settle 才交
        await controller.settle(handedOver: true)
        #expect(shots.take() == jpeg)
        #expect(shots.take() == nil)
    }

    @Test("一场截了几张:交最后截的一张")
    func multipleScreenshotsHandOverLast() async {
        let surface = Surface()
        let shots = PointingScreenshots()
        let counter = Counter()  // 假取图路:第几张给第几号图
        let controller = make(surface, screenshots: shots) { _ in
            ResolvedPointing(target: nil, point: .zero, region: self.region, imageJPEG: await counter.nextJPEG())
        }
        await controller.begin()
        surface.onToolbarTap?(.screenshot)
        surface.onGestureBegan?()
        surface.onGesture?(.screenshot(region))
        surface.onToolbarTap?(.screenshot)  // 截一张自动卸:再截要再装填
        surface.onGestureBegan?()
        surface.onGesture?(.screenshot(CGRect(x: 0, y: 0, width: 10, height: 10)))
        let inputs = await controller.finish()
        var images: [Data] = []
        for input in inputs { if let jpeg = input.imageJPEG { images.append(jpeg) } }
        #expect(images == [Data([1]), Data([2])])
        await controller.settle(handedOver: true)
        #expect(shots.take() == Data([2]))  // 只带得下一张:最后截的
        #expect(shots.take() == nil)
    }

    @Test("交出去了没人取(这句话没引发任何观察):下一场收音开始时槽清空,图不留给不相干的任务")
    func beginClearsStaleScreenshot() async {
        let surface = Surface()
        let shots = PointingScreenshots()
        let controller = make(surface, screenshots: shots) { _ in
            ResolvedPointing(target: nil, point: .zero, region: self.region, imageJPEG: self.jpeg)
        }
        await controller.begin()
        surface.onToolbarTap?(.screenshot)
        surface.onGestureBegan?()
        surface.onGesture?(.screenshot(region))
        _ = await controller.finish()
        await controller.settle(handedOver: true)
        #expect(shots.take() != nil)  // 这一场正常交付
        // 没人取(主 Agent 纯文本回复、没派活):图停在槽里
        shots.publish(jpeg)
        await controller.begin()  // 下一场收音开始
        #expect(shots.take() == nil)
    }

    @Test("截图这一场没交出去(没听到内容、作废):不 publish,传感器取不到")
    func screenshotNotHandedOverStaysUnpublished() async {
        let surface = Surface()
        let shots = PointingScreenshots()
        let controller = make(surface, screenshots: shots) { _ in
            ResolvedPointing(target: nil, point: .zero, region: self.region, imageJPEG: self.jpeg)
        }
        await controller.begin()
        surface.onToolbarTap?(.screenshot)
        surface.onGestureBegan?()
        surface.onGesture?(.screenshot(region))
        _ = await controller.finish()
        await controller.settle(handedOver: false)
        #expect(shots.take() == nil)

        // 作废的一场:同样不交
        await controller.begin()
        surface.onGestureBegan?()
        surface.onGesture?(.screenshot(region))
        await controller.cancel()
        #expect(shots.take() == nil)
    }

    @Test("截图没截出来(范围定下了、图没截到):输入带范围不带图,消息写得明白")
    func screenshotWithoutImage() async {
        let surface = Surface()
        let shots = PointingScreenshots()
        let controller = make(surface, screenshots: shots) { _ in
            ResolvedPointing(target: nil, point: CGPoint(x: 400, y: 350), region: self.region, imageJPEG: nil)
        }
        await controller.begin()
        surface.onToolbarTap?(.screenshot)
        surface.onGestureBegan?()
        surface.onGesture?(.screenshot(region))
        let inputs = await controller.finish()
        #expect(inputs == [PointingInput(tool: .screenshot, point: CGPoint(x: 400, y: 350),
                                         target: nil, region: region, imageJPEG: nil)])
        await controller.settle(handedOver: true)
        #expect(shots.take() == nil)  // 没截到:没有图可交
    }

    /// 截图取图路(纯几何之外的分流逻辑):拖矩形、点窗口、点不到窗口回整屏、截不出来如实返回
    @Test("截图取图:拖矩形取那一块;单击取点下窗口整窗,点不到窗口取整屏;截不出来带范围不带图")
    func resolveScreenshotPaths() async {
        let wholeScreen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let windowFrame = CGRect(x: 20, y: 30, width: 800, height: 600)
        let seen = RectLog()
        func capture(_ rect: CGRect) async -> Data? {
            await seen.record(rect)
            return jpeg
        }
        // 拖矩形:取那一块,锚点是右下角
        let drag = await PointingResolving.resolveScreenshot(
            .screenshot(region), windowBounds: { _ in nil }, displayFrame: { _ in nil }, capture: capture)
        #expect(drag.region == region && drag.imageJPEG == jpeg && drag.target == nil)
        #expect(drag.point == CGPoint(x: region.maxX, y: region.maxY))
        #expect(await seen.last == region)
        // 单击点下窗口:取整窗
        let tap = await PointingResolving.resolveScreenshot(
            .screenshotWindow(CGPoint(x: 100, y: 100)), windowBounds: { _ in windowFrame },
            displayFrame: { _ in wholeScreen }, capture: capture)
        #expect(tap.region == windowFrame && tap.imageJPEG == jpeg)
        #expect(tap.point == CGPoint(x: 100, y: 100))  // 点窗口的锚点还是那一点
        #expect(await seen.last == windowFrame)
        // 点不到窗口:取整屏(显示器帧)
        let miss = await PointingResolving.resolveScreenshot(
            .screenshotWindow(CGPoint(x: 100, y: 100)), windowBounds: { _ in nil },
            displayFrame: { _ in wholeScreen }, capture: capture)
        #expect(miss.region == wholeScreen && miss.imageJPEG == jpeg)
        // 截不出来:范围照给,图是 nil
        let failed = await PointingResolving.resolveScreenshot(
            .screenshot(region), windowBounds: { _ in nil }, displayFrame: { _ in nil }, capture: { _ in nil })
        #expect(failed.region == region && failed.imageJPEG == nil)
        // 连范围都没定下来(点不到窗口、也没有显示器帧):只有锚点
        let nothing = await PointingResolving.resolveScreenshot(
            .screenshotWindow(CGPoint(x: 100, y: 100)), windowBounds: { _ in nil },
            displayFrame: { _ in nil }, capture: capture)
        #expect(nothing.region == nil && nothing.imageJPEG == nil && nothing.point == CGPoint(x: 100, y: 100))
    }
}
