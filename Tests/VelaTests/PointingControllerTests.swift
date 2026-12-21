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
                      resolve: @escaping @Sendable (PointingGesture) async -> ResolvedPointing = { await Self.resolved($0) })
        -> PointingController {
        PointingController(surface: surface, keys: keys, resolver: .init(
            prepare: {
                probes.prepared += 1
                return 7
            },
            discard: { probes.discarded += 1 },
            resolve: { gesture, _ in await resolve(gesture) }))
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
}
