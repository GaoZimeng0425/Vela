import CoreGraphics
import Foundation
import ScreenContext
import Session
import Testing
import TestWaits
@testable import Vela

/// 一批待发的指向(ADR-0019 P2)的调度:开批、交出、作废、移交;两批交错;手势 → 查 → 记号;
/// 钉住的元素按归属放。覆盖窗、工具栏与工具键用假件
@MainActor
@Suite("PointingController", .timeLimit(.minutes(5)))
struct PointingControllerTests {
    /// 代替覆盖窗与工具栏。真覆盖窗的语义这里照做:begin 清屏上的全部记号与笔迹,
    /// end(owner:) 只清那一批的,endAll 全清,remove(ordinal:) 撤一处
    final class Surface: PointingSurfacing {
        var onGesture: (@MainActor (PointingGesture) -> Void)?
        var onGestureBegan: (@MainActor () -> Void)?
        var onToolbarTap: (@MainActor (PointingTool) -> Void)?
        var onCapsuleClose: (@MainActor () -> Void)?
        var onMarkerRemove: (@MainActor (_ owner: UInt64, _ ordinal: Int) -> Void)?
        var log: [String] = []
        var markers: [PointingMarker] = []

        func begin(_ options: PointingBatchOptions) {
            log.append("begin(\(options.owner),toolbar=\(options.showsToolbar ? "on" : "off"),keys=\(options.enablesToolKeys ? "on" : "off"))")
            // 真工具栏同款:选项要才浮
            log.append(options.showsToolbar ? "toolbar.on" : "toolbar.off")
            markers = [] // 现有 begin 语义:开新批清屏上的记号
        }

        /// 真实现同款:不动覆盖窗(记号与笔迹都是这一批的),只记工具栏跟锚走了
        func retakeArm(_ options: PointingBatchOptions) {
            log.append("retake(\(options.owner),toolbar=\(options.showsToolbar ? "on" : "off"),keys=\(options.enablesToolKeys ? "on" : "off"))")
        }

        func end(owner: UInt64) {
            log.append("end(\(owner))")
            markers.removeAll { $0.owner == owner } // 真覆盖窗同款:只清这一批的
        }

        func endToolbar() { log.append("toolbar.off") }

        func endAll() {
            log.append("endAll")
            markers = []
        }

        func setLoaded(_ tool: PointingTool?) { log.append("loaded=\(tool?.number ?? 0)") } // 0 = 没装填
        func show(marker: PointingMarker) {
            markers.append(marker)
            markerLog.append(marker)
        }

        func remove(_ ordinal: Int) {
            log.append("remove(\(ordinal))")
            markers.removeAll { $0.ordinal == ordinal } // 真覆盖窗同款:记号与它的笔迹一并收
        }

        func cancelGesture() { log.append("cancelGesture") }

        var loadedLog: [String] { log.filter { $0.hasPrefix("loaded=") } }
        /// show 过的全部(按先后):屏上的会被 end(owner:) 清走,历史留着对拍
        var markerLog: [PointingMarker] = []
    }

    final class Keys: PointingKeySourcing {
        var onDown: (@MainActor (PointingTool) -> Void)?
        var onUp: (@MainActor (PointingTool) -> Void)?
        var log: [String] = []

        func install() {}
        func setActive(_ active: Bool) { log.append(active ? "keys.on" : "keys.off") }
    }

    /// 组装根那头的计数:开批登记了几次代号、按归属放掉了几批、查找回来了几次
    @MainActor
    final class Probes {
        var begun: [UInt64] = []
        var dropped: [UInt64] = []
        private(set) var resolved = 0

        func noteResolved() { resolved += 1 }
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
            begin: { probes.begun.append($0) },
            drop: { probes.dropped.append($0) },
            resolve: { gesture, _ in
                await probes.noteResolved()
                return await resolve(gesture)
            }),
        screenshots: screenshots,
        clock: { nil }) // 按下时刻另有用例盯;这里对拍整条输入
    }

    /// 图钉认出「删除」、落点就是那一点;圈选认不出、落点是环的重心
    private static func resolved(_ gesture: PointingGesture) -> ResolvedPointing {
        switch gesture {
        case .pin(let point): ResolvedPointing(target: PointedElement(ref: "e1", role: "AXButton", label: "删除", appName: "备忘录"), point: point)
        case .select(let point, _): ResolvedPointing(target: PointedElement(ref: "e9", role: "AXWindow", label: "未命名", appName: "备忘录"), point: point)
        case .lasso(let loop): ResolvedPointing(target: nil, point: LassoSampling.centroid(of: loop) ?? .zero)
        case .selectBox, .screenshot, .screenshotWindow, .arrow: ResolvedPointing(target: nil, point: gesture.anchor)
        }
    }

    @Test("选择器(ADR-0050):点一下按「点 + 层级」钉,批号照旧第一处之前登记、只登记一次;做完不卸装填;没读到链按没认出兜底")
    func selectorPinsPointAndLevel() async {
        let surface = Surface()
        let probes = Probes()
        let controller = make(surface, Keys(), probes: probes, resolve: { gesture in
            guard case .select(let point, let level) = gesture, level == 2 else {
                return ResolvedPointing(target: nil, point: gesture.anchor) // 没读到链的那次:按没认出兜底
            }
            #expect(level == 2) // 「点 + 层级」走到解析:钉悬停链上选中的那级
            return ResolvedPointing(target: PointedElement(ref: "e9", role: "AXWindow", label: "未命名", appName: "备忘录"), point: point)
        })
        var reported: [PointingInput] = []
        controller.onPointed = { _, _, input in reported.append(input) }
        await controller.begin(.voice(owner: 1))
        surface.onToolbarTap?(.selector)
        #expect(surface.loadedLog.last == "loaded=1") // 工具键 1:选择器
        surface.onGestureBegan?()
        surface.onGesture?(.select(point: at, level: 2))
        await TestWaits.untilOnMain { reported.count == 1 }
        #expect(probes.begun == [1]) // 第一处要查元素的指点之前登记
        #expect(reported.first?.tool == .selector && reported.first?.target?.role == "AXWindow")
        #expect(surface.loadedLog.last == "loaded=1") // 做完手势不卸(与图钉同口径)
        surface.onGestureBegan?()
        surface.onGesture?(.select(point: CGPoint(x: 1, y: 2), level: nil)) // 悬停没读到链
        await TestWaits.untilOnMain { reported.count == 2 }
        #expect(reported.last?.target == nil && probes.begun == [1]) // 没认出兜底;代号不再登记第二次
        let inputs = await controller.finish(owner: 1)
        #expect(inputs.count == 2 && inputs.first?.point == at)
    }

    // MARK: - 框选多选(ADR-0057 决定 2)

    /// 框选解析替身:按排序返回 N 处(锚在各元素框右下角,与 pinElements 的产物同形)
    private static func boxResolved(_ targets: [ResolvedTarget]) -> @Sendable (PointingGesture) async -> ResolvedPointing {
        { gesture in
            guard case .selectBox = gesture else { return await Self.resolved(gesture) }
            return ResolvedPointing(targets: targets)
        }
    }

    @Test("框选:一个手势钉 N 处、序号连号按排序;每处一条「用户指了」输入与一根记号(锚各元素右下角);在途不占序号不放占位;做完不卸装填")
    func selectBoxPinsManyInOrder() async {
        let first = PointedElement(ref: "e1", role: "AXButton", label: "删除", appName: "备忘录")
        let second = PointedElement(ref: "e2", role: "AXButton", label: "发送", appName: "备忘录")
        let anchors = [CGPoint(x: 130, y: 32), CGPoint(x: 250, y: 32)]
        let surface = Surface()
        let probes = Probes()
        let controller = make(surface, Keys(), probes: probes,
                              resolve: Self.boxResolved([
                                  ResolvedTarget(element: first, anchor: anchors[0]),
                                  ResolvedTarget(element: second, anchor: anchors[1]),
                              ]))
        var reported: [(ordinal: Int, input: PointingInput)] = []
        controller.onPointed = { _, ordinal, input in reported.append((ordinal, input)) }
        await controller.begin(.voice(owner: 1))
        surface.onToolbarTap?(.selector)
        surface.onGestureBegan?()
        surface.onGesture?(.selectBox(box: CGRect(x: 10, y: 10, width: 260, height: 40), pressedAt: CGPoint(x: 10, y: 10)))
        await TestWaits.untilOnMain { reported.count == 2 }
        // 在途时不放占位记号;落定一次放两处,序号连号(1、2),记号锚各元素右下角不叠在一处
        #expect(surface.markerLog.map(\.ordinal) == [1, 2])
        #expect(surface.markerLog.map(\.anchor) == anchors)
        #expect(surface.markerLog.map { $0.target?.ref } == ["e1", "e2"])
        #expect(reported.map(\.ordinal) == [1, 2])
        #expect(reported.map { $0.input.point } == anchors) // 每处的输入点 = 它的锚
        #expect(reported.map { $0.input.target?.ref } == ["e1", "e2"])
        #expect(probes.begun == [1]) // 框选查元素:第一处之前登记一次
        #expect(surface.loadedLog.last == "loaded=1") // 做完不卸装填
        let inputs = await controller.finish(owner: 1)
        #expect(inputs.map { $0.target?.ref } == ["e1", "e2"])
        #expect(inputs.allSatisfy { $0.tool == .selector && $0.region == nil })
        #expect(inputs.allSatisfy { $0.imageJPEG == nil })
    }

    @Test("框选一个都没收到:一条 target = nil 的输入(落点框中心),渲染沿用「没认出元素」行,记号一处")
    func selectBoxEmptyFallsBackToOne() async {
        let box = CGRect(x: 10, y: 10, width: 260, height: 40)
        let surface = Surface()
        let controller = make(surface, Keys(), resolve: Self.boxResolved([
            ResolvedTarget(element: nil, anchor: CGPoint(x: box.midX, y: box.midY)),
        ]))
        var reported: [PointingInput] = []
        controller.onPointed = { _, _, input in reported.append(input) }
        await controller.begin(.draft(owner: 1))
        surface.onToolbarTap?(.selector)
        surface.onGestureBegan?()
        surface.onGesture?(.selectBox(box: box, pressedAt: CGPoint(x: 10, y: 10)))
        await TestWaits.untilOnMain { reported.count == 1 }
        #expect(reported.first?.target == nil && reported.first?.point == CGPoint(x: 140, y: 30))
        #expect(surface.markerLog.map(\.ordinal) == [1]) // 一处记号
        let inputs = await controller.finish(owner: 1)
        #expect(inputs.count == 1 && inputs.first?.target == nil)
        // 渲染零改动:没认出的行照旧
        let line = PointingMessage.render(transcript: "试试", pointed: inputs)
        #expect(line.contains("没认出元素 @(140,30)"))
    }

    @Test("框选的两批序号接着连号;框选与点选混批:点选占位记号照旧、序号不撞")
    func selectBoxOrdinalsContinueAcrossGestures() async {
        let first = PointedElement(ref: "e1", role: "AXButton", label: "甲", appName: "备忘录")
        let second = PointedElement(ref: "e2", role: "AXButton", label: "乙", appName: "备忘录")
        let surface = Surface()
        let controller = make(surface, Keys()) { gesture in
            switch gesture {
            case .selectBox:
                return ResolvedPointing(targets: [ResolvedTarget(element: first, anchor: CGPoint(x: 50, y: 20)),
                                                  ResolvedTarget(element: second, anchor: CGPoint(x: 90, y: 20))])
            case .select(let point, _):
                return ResolvedPointing(target: PointedElement(ref: "e3", role: "AXButton", label: "丙", appName: "备忘录"), point: point)
            default:
                return await Self.resolved(gesture)
            }
        }
        var ordinals: [Int] = []
        controller.onPointed = { _, ordinal, _ in ordinals.append(ordinal) }
        await controller.begin(.voice(owner: 1))
        surface.onToolbarTap?(.selector)
        surface.onGestureBegan?()
        surface.onGesture?(.selectBox(box: CGRect(x: 0, y: 0, width: 100, height: 40), pressedAt: CGPoint(x: 0, y: 0)))
        await TestWaits.untilOnMain { ordinals.count == 2 }
        surface.onGestureBegan?()
        surface.onGesture?(.select(point: CGPoint(x: 10, y: 60), level: 0)) // 混批:点选接着框选
        await TestWaits.untilOnMain { ordinals.count == 3 }
        #expect(ordinals == [1, 2, 3]) // 连号不撞:框选两处 1、2,点选 3(占位记号 3 同号换掉)
        #expect(surface.markerLog.map(\.ordinal) == [1, 2, 3, 3]) // 点选在途的占位 3,落定同号换上
        _ = await controller.finish(owner: 1)
    }

    @Test("框选多处落定:报第一处的回调里这一批被作废,后面的处不放记号、不占号(不留无账的记号)")
    func selectBoxStopsWhenBatchGoesMidway() async {
        let first = PointedElement(ref: "e1", role: "AXButton", label: "甲", appName: "备忘录")
        let second = PointedElement(ref: "e2", role: "AXButton", label: "乙", appName: "备忘录")
        let surface = Surface()
        let controller = make(surface, Keys(), resolve: Self.boxResolved([
            ResolvedTarget(element: first, anchor: CGPoint(x: 50, y: 20)),
            ResolvedTarget(element: second, anchor: CGPoint(x: 90, y: 20)),
        ]))
        var reported: [Int] = []
        controller.onPointed = { [weak controller] _, ordinal, _ in
            reported.append(ordinal)
            controller?.cancelNow(owner: 1) // 报第一处时就作废这一批(同步,落定循环还没走完)
        }
        await controller.begin(.voice(owner: 1))
        surface.onToolbarTap?(.selector)
        surface.onGestureBegan?()
        surface.onGesture?(.selectBox(box: CGRect(x: 0, y: 0, width: 100, height: 40), pressedAt: CGPoint(x: 0, y: 0)))
        await TestWaits.untilOnMain { reported.count == 1 } // 落定循环是同步跑完的:看到第一处时整段已结束
        #expect(reported == [1]) // 只报第一处
        #expect(surface.markerLog.map(\.ordinal) == [1]) // 第二处不放记号(放了就是一根无账的记号)
        // 不占号:序号计数跨批接着数,下一批的第一处是 2(第二处在批没了之后还发了号的话这里是 3)
        await controller.begin(.voice(owner: 2))
        surface.onToolbarTap?(.selector)
        surface.onGestureBegan?()
        surface.onGesture?(.select(point: CGPoint(x: 10, y: 60), level: 0))
        await TestWaits.untilOnMain { reported.count == 2 }
        #expect(reported == [1, 2])
        _ = await controller.finish(owner: 2)
    }

    @Test("开批:工具栏按选项浮、工具键跟 enablesToolKeys 走,没装填。交出:卸下、作废手势、收起、停用;没指点就交空的")
    func beginAndFinish() async {
        let surface = Surface()
        let keys = Keys()
        let probes = Probes()
        let controller = make(surface, keys, probes: probes)
        await controller.begin(.voice(owner: 1))
        #expect(surface.log == ["begin(1,toolbar=on,keys=on)", "toolbar.on"] && keys.log == ["keys.on"])
        #expect(probes.begun.isEmpty) // 开批不登记代号:第一处指点之前才登记
        let inputs = await controller.finish(owner: 1)
        #expect(inputs.isEmpty)
        #expect(probes.begun.isEmpty) // 没指过的批,收走也不占号
        #expect(surface.log == ["begin(1,toolbar=on,keys=on)", "toolbar.on", "cancelGesture", "loaded=0", "toolbar.off", "end(1)", "endAll"])
        #expect(keys.log == ["keys.on", "keys.off"])
        // 没开过的批收、作废:什么都不做
        let idle = Surface()
        let idleKeys = Keys()
        let idleController = make(idle, idleKeys)
        #expect(await idleController.finish(owner: 9).isEmpty)
        await idleController.cancel(owner: 9)
        await idleController.settle(owner: 9, handedOver: false)
        #expect(idle.log.isEmpty && idleKeys.log.isEmpty)
    }

    @Test("批号跟着指点走:没指过的批不登记、交出去当场退号;指过的批第一处指点之前登记、交出去后号留给组装层放")
    func batchNumbersFollowPointing() async {
        let probes = Probes()
        let controller = make(Surface(), Keys(), probes: probes)
        await controller.begin(.voice(owner: 1))
        _ = await controller.finish(owner: 1)
        await controller.settle(owner: 1, handedOver: true)
        #expect(probes.begun.isEmpty && probes.dropped == [1]) // 没指过:不登记,交出时退号(空放)

        let pointed = Probes()
        let surface = Surface()
        let second = make(surface, Keys(), probes: pointed)
        await second.begin(.draft(owner: 2))
        surface.onToolbarTap?(.pin)
        surface.onGestureBegan?()
        surface.onGesture?(.pin(at))
        await TestWaits.untilOnMain { pointed.begun == [2] } // 第一处指点之前登记
        let inputs = await second.finish(owner: 2)
        #expect(inputs.count == 1)
        await second.settle(owner: 2, handedOver: true)
        #expect(pointed.dropped.isEmpty) // 交出去了:号仍有效,归 PointingPins 全收尾时退

        let shotsOnly = Probes() // 只截了图的批:不查元素,同样不登记
        let shotSurface = Surface()
        let third = make(shotSurface, Keys(), probes: shotsOnly)
        await third.begin(.draft(owner: 3))
        shotSurface.onToolbarTap?(.screenshot)
        shotSurface.onGestureBegan?()
        shotSurface.onGesture?(.screenshot(region))
        let shotInputs = await third.finish(owner: 3)
        #expect(shotInputs.count == 1)
        await third.settle(owner: 3, handedOver: true)
        #expect(shotsOnly.begun.isEmpty && shotsOnly.dropped == [3]) // 只截图:不登记,交出时退号
    }

    @Test("对话窗口那路:工具栏也浮出(2026-12-29 用户定)、工具键不上;交出时照常收")
    func draftBeginShowsToolbarWithoutKeys() async {
        let surface = Surface()
        let keys = Keys()
        let controller = make(surface, keys)
        await controller.begin(.draft(owner: 2))
        #expect(surface.log == ["begin(2,toolbar=on,keys=off)", "toolbar.on"]) // 覆盖窗照建,工具栏浮出
        #expect(keys.log == ["keys.off"]) // 工具键不上
        let inputs = await controller.finish(owner: 2)
        #expect(inputs.isEmpty)
        #expect(surface.log == ["begin(2,toolbar=on,keys=off)", "toolbar.on", "cancelGesture", "loaded=0", "toolbar.off", "end(2)", "endAll"])
        #expect(keys.log == ["keys.off", "keys.off"]) // 本来就没上,交出再多关一次也无害
    }

    @Test("手势做完一个查一个,按先后交出去;代号在第一处指点之前登记一次;交出去后钉住的元素归组装层;落定一处报一次")
    func collectsInOrder() async {
        let surface = Surface()
        let keys = Keys()
        let probes = Probes()
        let controller = make(surface, keys, probes: probes)
        var reported: [UInt64] = []
        controller.onPointed = { owner, _, _ in reported.append(owner) }
        await controller.begin(.voice(owner: 1))
        keys.onDown?(.pin)
        surface.onGestureBegan?()
        surface.onGesture?(.pin(at))
        await TestWaits.untilOnMain { reported.count == 1 } // 第一处落定:报一次
        keys.onUp?(.pin)
        surface.onToolbarTap?(.lasso)
        surface.onGestureBegan?()
        surface.onGesture?(.lasso(loop))
        let inputs = await controller.finish(owner: 1)
        #expect(inputs == [PointingInput(tool: .pin, point: at, target: delete),
                           PointingInput(tool: .lasso, point: CGPoint(x: 20, y: 20), target: nil)])
        #expect(reported == [1, 1]) // 两处落定,都报给这一批的归属
        #expect(probes.begun == [1] && probes.dropped.isEmpty)
        // 记号(show 过的历史):做完先放一个没认出的,认出后换上;都带归属
        #expect(surface.markerLog.map(\.ordinal) == [1, 1, 2, 2])
        #expect(surface.markerLog.map(\.owner) == [1, 1, 1, 1])
        #expect(surface.markerLog.map { $0.target != nil } == [false, true, false, false])
        // 按住工具键 → 图钉做完还装填着 → 松键卸下 → 工具栏点圈选 → 画完不自动卸(2026-12-29 用户定) → 结束
        #expect(surface.loadedLog == ["loaded=1", "loaded=1", "loaded=0", "loaded=2", "loaded=2", "loaded=0"])
        await controller.settle(owner: 1, handedOver: true)
        #expect(probes.dropped.isEmpty) // 交出去了:钉归组装层,控制器不碰
    }

    @Test("两批交错:后开的批接手装填态;先开的 finish 只收自己的——另一批的装填与记号留着,工具栏与工具键关掉")
    func twoBatchesInterleave() async {
        let surface = Surface()
        let keys = Keys()
        let probes = Probes()
        let controller = make(surface, keys, probes: probes)
        // 收音批 1 进行中,指向一处
        await controller.begin(.voice(owner: 1))
        surface.onToolbarTap?(.pin)
        surface.onGestureBegan?()
        surface.onGesture?(.pin(at))
        await TestWaits.untilOnMain { surface.markers.count == 2 }
        // 对话窗口那路(批 2)接手装填态:工具键关、工具栏跟锚切到对话窗口旁、屏上的记号照现有规则清掉
        await controller.begin(.draft(owner: 2))
        #expect(keys.log == ["keys.on", "keys.off"])
        #expect(surface.log.suffix(2) == ["begin(2,toolbar=on,keys=off)", "toolbar.on"]) // 批 2 开出:工具栏跟着浮
        #expect(surface.markers.isEmpty)
        surface.onGestureBegan?()
        surface.onGesture?(.lasso(loop)) // 没装填:不算手势
        #expect(surface.markers.isEmpty)
        keys.onDown?(.pin)
        #expect(surface.loadedLog.last == "loaded=1") // 装填态归批 2
        surface.onGestureBegan?()
        surface.onGesture?(.pin(CGPoint(x: 1, y: 2)))
        await TestWaits.untilOnMain { surface.markers.count == 2 }
        // 收音批收:只收自己的
        let first = await controller.finish(owner: 1)
        #expect(first.count == 1 && first.first?.tool == .pin)
        #expect(probes.dropped.isEmpty) // 交出去了,钉还挂着
        #expect(surface.markers.count == 2) // 批 2 的记号留着(批 1 的清了)
        #expect(surface.markers.allSatisfy { $0.owner == 2 })
        #expect(surface.loadedLog.last == "loaded=1") // 不卸批 2 的装填
        #expect(keys.log == ["keys.on", "keys.off"]) // 工具键关掉(begin(2) 关的;finish(1) 不碰装填态归别批的工具键)
        #expect(!surface.log.contains("endAll")) // 批 2 还开着:覆盖窗不收
        // 批 2 收:全收走
        let second = await controller.finish(owner: 2)
        #expect(second.count == 1 && second.first?.tool == .pin)
        #expect(surface.markers.isEmpty && surface.log.contains("endAll"))
        #expect(surface.loadedLog.last == "loaded=0")
    }

    @Test("同号 begin 幂等:批账(攒下的指向、钉的归属标记、在途的查找)与屏上的记号都不动;别的批号 begin 照旧清屏重开")
    func beginSameOwnerIsIdempotent() async {
        let gate = Gate()
        let surface = Surface()
        let keys = Keys()
        let probes = Probes()
        let controller = make(surface, keys, probes: probes) { gesture in
            await gate.wait()
            return await Self.resolved(gesture)
        }
        // 批 1:钉一处,查找停在闸门上(在途),记号上了屏,代号登记过
        await controller.begin(.draft(owner: 1))
        surface.onToolbarTap?(.pin)
        surface.onGestureBegan?()
        surface.onGesture?(.pin(at))
        await gate.waitUntilWaiting()
        await TestWaits.untilOnMain { surface.markers.count == 1 }
        #expect(probes.begun == [1])
        // 同号再 begin(对话窗口换工具、夺回装填态走的路):不开新账、不清记号、不碰在途的查找;
        // 工具栏跟锚走(retake)
        await controller.begin(.draft(owner: 1))
        #expect(surface.log.filter { $0.hasPrefix("begin(") } == ["begin(1,toolbar=on,keys=off)"]) // 没再走 surface.begin
        #expect(surface.log.contains("retake(1,toolbar=on,keys=off)")) // 接手装填态,工具栏跟到这一批的锚旁
        #expect(surface.markers.map(\.owner) == [1]) // 屏上属于它的记号还在
        #expect(probes.begun == [1]) // 钉的归属标记没重开:代号没再登记
        // 别的批号:开新批的既有规则不变——surface.begin 清屏,装填态跟着换主
        await controller.begin(.draft(owner: 2))
        #expect(surface.log.filter { $0.hasPrefix("begin(") } == ["begin(1,toolbar=on,keys=off)", "begin(2,toolbar=on,keys=off)"])
        #expect(surface.markers.isEmpty) // 开新批清屏上的记号
        keys.onDown?(.pin)
        #expect(surface.loadedLog.last == "loaded=1") // 装填态归批 2
        // 批 1 在途的查找落定:照收进批 1(账没被重开摘走)
        var reported: [(owner: UInt64, order: Int)] = []
        controller.onPointed = { owner, order, _ in reported.append((owner, order)) }
        await gate.open()
        await TestWaits.untilOnMain { reported.count == 1 && reported[0].owner == 1 && reported[0].order == 1 }
        #expect(surface.markers.map(\.owner) == [1]) // 认出后换上有目标的记号,还带批 1 的归属
        let inputs = await controller.finish(owner: 1)
        #expect(inputs.count == 1)
        await controller.settle(owner: 1, handedOver: true)
        #expect(probes.dropped.isEmpty) // 同号 begin 没重开批账:钉的归属标记还在,交出去按移交处理,不退号
        await controller.cancel(owner: 2)
    }

    @Test("撤一处(指向块的 x 汇进来的):账、记号与笔迹都走;钉不单独解")
    func removePointingRemovesAccountAndMarker() async {
        let surface = Surface()
        let probes = Probes()
        let controller = make(surface, Keys(), probes: probes)
        await controller.begin(.draft(owner: 1))
        surface.onToolbarTap?(.pin)
        surface.onGestureBegan?()
        surface.onGesture?(.pin(at))
        await TestWaits.untilOnMain { surface.markers.count == 2 } // 没认出的先上屏,认出后换上有目标的
        // 撤掉这一处:账、记号与笔迹都走;钉不单独解(到这件事做完一起放)
        #expect(controller.remove(1, owner: 1))
        #expect(surface.markers.isEmpty && surface.log.contains("remove(1)"))
        #expect(probes.dropped.isEmpty)
        _ = await controller.finish(owner: 1)
        #expect(controller.remove(1, owner: 1) == false) // 收走的批不撤;账已空,交出去是空的
        await controller.settle(owner: 1, handedOver: false) // 没交出去:钉当场放
        #expect(probes.dropped == [1])
    }

    @Test("撤光之后再交出:账空不算移交,钉与批号当场退(不留到重启)")
    func emptyAfterRemovalDropsOnHandOver() async {
        let surface = Surface()
        let probes = Probes()
        let controller = make(surface, Keys(), probes: probes)
        // 收音批装填图钉指一处:代号登记、钉挂着
        await controller.begin(.voice(owner: 1))
        surface.onToolbarTap?(.pin)
        surface.onGestureBegan?()
        surface.onGesture?(.pin(at))
        await TestWaits.untilOnMain { surface.markers.count == 2 }
        #expect(probes.begun == [1])
        // 把这一处 x 光:账空、记号清;钉不动(口径:撤不单独解)
        #expect(controller.remove(1, owner: 1))
        #expect(surface.markers.isEmpty)
        // 松手交出:finish 返回空,自己不退号(与「指了就交」同一条路);settle 的移交分支不再只看 ownsPins,
        // 账空按退号走——不然钉与批号没有再放的路径,活到重启
        let inputs = await controller.finish(owner: 1)
        #expect(inputs.isEmpty && probes.dropped.isEmpty)
        await controller.settle(owner: 1, handedOver: true)
        #expect(probes.dropped == [1])
    }

    @Test("撤的是序号:查找在途时撤掉,落定后不收、记号不放")
    func selectionRemoveDropsInFlightResult() async {
        @MainActor final class Tally { var resolved = 0 } // 查找放行的探针:等它 +1 再断言,不靠猜时序
        let tally = Tally()
        let gate = Gate()
        let surface = Surface()
        let controller = make(surface) { _ in
            await gate.wait()
            await MainActor.run { tally.resolved += 1 }
            return ResolvedPointing(target: nil, point: .zero)
        }
        var reported: [Int] = []
        controller.onPointed = { _, order, _ in reported.append(order) }
        await controller.begin(.draft(owner: 1))
        surface.onToolbarTap?(.pin)
        surface.onGestureBegan?()
        surface.onGesture?(.pin(at))
        await gate.waitUntilWaiting()
        await TestWaits.untilOnMain { surface.markers.count == 1 } // 没认出的先上屏
        // 查找在途时撤掉这一处:落定后不收、记号不放
        #expect(controller.remove(1, owner: 1))
        await gate.open()
        await TestWaits.untilOnMain { tally.resolved == 1 } // 查找真放行了
        #expect(reported.isEmpty && surface.markers.isEmpty) // 结果丢弃
        _ = await controller.finish(owner: 1)
        #expect(controller.remove(1, owner: 1) == false) // 账里已经没有它了
    }

    @Test("胶囊关掉(endArming):卸装填、收胶囊;批与屏上的记号留着,再进到同一批不动账")
    func endArmingKeepsBatchForCapsule() async {
        let surface = Surface()
        let probes = Probes()
        let controller = make(surface, Keys(), probes: probes)
        await controller.begin(.draft(owner: 1))
        surface.onToolbarTap?(.pin)
        surface.onGestureBegan?()
        surface.onGesture?(.pin(at))
        await TestWaits.untilOnMain { surface.markers.count == 2 }
        // 关胶囊:卸装填、收胶囊;批、记号、钉的归属标记都留着(发送或作废才清)
        controller.endArming()
        #expect(surface.loadedLog.last == "loaded=0" && surface.log.contains("toolbar.off"))
        #expect(surface.markers.count == 2 && probes.begun == [1])
        // 再点「指点」:进到同一批(同号幂等),批账不动、胶囊再浮出
        await controller.begin(.draft(owner: 1))
        #expect(surface.log.filter { $0.hasPrefix("begin(") } == ["begin(1,toolbar=on,keys=off)"]) // 没重开批
        #expect(surface.log.contains("retake(1,toolbar=on,keys=off)"))
        _ = await controller.finish(owner: 1)
        #expect(probes.dropped.isEmpty) // 钉随批移交,不退
    }

    @Test("cancel 只作废这一批:在飞的查找作废、钉按归属放、记号清掉;别的批的钉与查找都不动")
    func cancelIsolated() async {
        let gate = Gate()
        let surface = Surface()
        let keys = Keys()
        let probes = Probes()
        let controller = make(surface, keys, probes: probes) { _ in
            await gate.wait()
            return ResolvedPointing(target: nil, point: .zero)
        }
        // 批 1 指向一处,查找停在闸门上
        await controller.begin(.voice(owner: 1))
        surface.onToolbarTap?(.pin)
        surface.onGestureBegan?()
        surface.onGesture?(.pin(at))
        await gate.waitUntilWaiting()
        // 批 2 接手装填态后作废:批 1 的钉与在飞查找不动,批 2 的当场放
        await controller.begin(.draft(owner: 2))
        keys.onDown?(.pin) // 批 2 装填(装填态归它)
        #expect(surface.loadedLog.last == "loaded=1")
        await controller.cancel(owner: 2)
        #expect(probes.dropped == [2]) // 只放批 2 的
        #expect(surface.markers.isEmpty) // 批 2 没留下记号
        #expect(surface.loadedLog.last == "loaded=0") // 装填态归批 2:作废时卸下
        // 批 1 的查找落定:照收、照放记号(批 1 还开着,作废的批不报也不收的守卫碰不到它)
        var reported: [UInt64] = []
        controller.onPointed = { owner, _, _ in reported.append(owner) }
        await gate.open()
        await TestWaits.untilOnMain { reported == [1] }
        #expect(surface.markers.count == 1 && surface.markers.first?.owner == 1)
        // 批 1 正常交出,移交(settle 交出去不再放)
        let inputs = await controller.finish(owner: 1)
        #expect(inputs.count == 1)
        #expect(probes.dropped == [2])
        await controller.settle(owner: 1, handedOver: false) // 这句没交出去:批 1 的钉放掉
        #expect(probes.dropped == [2, 1])
        await controller.settle(owner: 1, handedOver: false) // 已经放过了:不再放
        #expect(probes.dropped == [2, 1])
    }

    @Test("onPointed:查找落定后按归属报一次;作废的批不报")
    func onPointedReportsResolvedOnly() async {
        let gate = Gate()
        let surface = Surface()
        let controller = make(surface) { _ in
            await gate.wait()
            return ResolvedPointing(target: nil, point: .zero)
        }
        var reported: [(owner: UInt64, tool: PointingTool)] = []
        controller.onPointed = { owner, _, input in reported.append((owner, input.tool)) }
        await controller.begin(.draft(owner: 3))
        surface.onToolbarTap?(.pin)
        surface.onGestureBegan?()
        surface.onGesture?(.pin(at))
        #expect(reported.isEmpty) // 还没落定
        await gate.open()
        await TestWaits.untilOnMain { reported.count == 1 }
        #expect(reported.first?.owner == 3 && reported.first?.tool == .pin)
        await controller.cancel(owner: 3)
        #expect(reported.count == 1) // 作废之后不再追加
        await controller.begin(.draft(owner: 4))
        surface.onToolbarTap?(.pin) // 装填(批 4 的装填态)
        surface.onGestureBegan?()
        surface.onGesture?(.pin(CGPoint(x: 5, y: 6))) // 批 4 落定报批 4
        await TestWaits.untilOnMain { reported.count == 2 }
        #expect(reported.last?.owner == 4)
        _ = await controller.finish(owner: 4)
    }

    @Test("没装填时按下不算手势:当场作废;没开批时的点击、按键、手势都不理")
    func ignoresWhenUnloadedOrIdle() async {
        let surface = Surface()
        let keys = Keys()
        let controller = make(surface, keys)
        surface.onGestureBegan?()
        surface.onToolbarTap?(.pin)
        keys.onDown?(.lasso)
        surface.onGesture?(.pin(at))
        #expect(surface.log == ["cancelGesture"] && surface.markers.isEmpty && keys.log.isEmpty)

        await controller.begin(.voice(owner: 1))
        surface.log = []
        surface.onGestureBegan?() // 开着批,但没装填
        #expect(surface.log == ["cancelGesture"])
        surface.onGesture?(.pin(at)) // 没开始过的手势
        #expect(surface.markers.isEmpty)
        _ = await controller.finish(owner: 1)
    }

    @Test("Esc:装填着就先卸下、算处理过;没装填不算,照旧是停")
    func escapeUnloadsFirst() async {
        let surface = Surface()
        let controller = make(surface)
        await controller.begin(.voice(owner: 1))
        #expect(!controller.unloadIfLoaded())
        surface.onToolbarTap?(.lasso)
        #expect(controller.unloadIfLoaded())
        #expect(surface.loadedLog == ["loaded=2", "loaded=0"])
        #expect(!controller.unloadIfLoaded())
        _ = await controller.finish(owner: 1)
        #expect(!controller.unloadIfLoaded()) // 收走后
    }

    @Test("按住工具键画圈、画到一半松了键:不作废这一笔,它照做完交上去;松键就卸了,做完也不重装")
    func gestureSurvivesKeyRelease() async {
        let surface = Surface()
        let keys = Keys()
        let controller = make(surface, keys)
        await controller.begin(.voice(owner: 1))
        keys.onDown?(.lasso)
        surface.onGestureBegan?()
        keys.onUp?(.lasso) // 画到一半
        #expect(surface.log == ["begin(1,toolbar=on,keys=on)", "toolbar.on", "loaded=2", "loaded=0"])
        surface.onGesture?(.lasso(loop))
        #expect(await controller.finish(owner: 1) == [PointingInput(tool: .lasso, point: CGPoint(x: 20, y: 20), target: nil)])
    }

    @Test("后开的批接手装填态:上一批装着的工具不带过来;上一批里还按着的工具键才松开也不算数")
    func heldKeyDoesNotLeakIntoNextBatch() async {
        let surface = Surface()
        let keys = Keys()
        let controller = make(surface, keys)
        await controller.begin(.voice(owner: 1))
        keys.onDown?(.pin)
        #expect(surface.loadedLog == ["loaded=1"])
        _ = await controller.finish(owner: 1)
        await controller.begin(.draft(owner: 2))
        keys.onUp?(.pin)
        #expect(surface.loadedLog == ["loaded=1", "loaded=0", "loaded=0"])
        keys.onDown?(.lasso)
        #expect(surface.loadedLog.last == "loaded=2")
        _ = await controller.finish(owner: 2)
    }

    @Test("交出的批收走时要等在途的查找:指了就交,这一处也交得上;开过的批收走了覆盖窗才收")
    func finishWaitsForInFlight() async {
        let gate = Gate()
        let surface = Surface()
        let controller = make(surface) { gesture in
            await gate.wait()
            return await Self.resolved(gesture)
        }
        await controller.begin(.voice(owner: 1))
        surface.onToolbarTap?(.pin)
        surface.onGestureBegan?()
        surface.onGesture?(.pin(at))
        let finishing = Task { await controller.finish(owner: 1) }
        await gate.waitUntilWaiting()
        await gate.open()
        let inputs = await TestWaits.value(finishing) // 不等在途的、或等不完:当场报红,不挂死
        #expect(inputs == [PointingInput(tool: .pin, point: at, target: delete)])
        #expect(surface.log.last == "endAll") // 最后一批收走:覆盖窗收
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
        await controller.begin(.voice(owner: 1))
        surface.onToolbarTap?(.screenshot)
        surface.onGestureBegan?()
        surface.onGesture?(.screenshot(region))
        #expect(shots.take() == nil) // 还没交出去:传感器取不到
        let inputs = await controller.finish(owner: 1)
        #expect(inputs == [PointingInput(tool: .screenshot, point: CGPoint(x: 400, y: 350),
                                         target: nil, region: region, imageJPEG: jpeg)])
        #expect(shots.take() == nil) // finish 不交,settle 才交
        await controller.settle(owner: 1, handedOver: true)
        #expect(shots.take() == jpeg)
        #expect(shots.take() == nil)
    }

    @Test("一批截了几张:交最后截的一张")
    func multipleScreenshotsHandOverLast() async {
        let surface = Surface()
        let shots = PointingScreenshots()
        // 假取图路:第一笔给 1 号图、第二笔给 2 号图(按手势给,不按完成序——两笔在途的查找完成顺序不定)
        let controller = make(surface, screenshots: shots) { gesture in
            ResolvedPointing(target: nil, point: .zero, region: self.region,
                             imageJPEG: gesture == .screenshot(self.region) ? Data([1]) : Data([2]))
        }
        await controller.begin(.voice(owner: 1))
        surface.onToolbarTap?(.screenshot)
        surface.onGestureBegan?()
        surface.onGesture?(.screenshot(region))
        surface.onGestureBegan?() // 装填保持(2026-12-29 用户定):不用再装,接着截第二张
        surface.onGesture?(.screenshot(CGRect(x: 0, y: 0, width: 10, height: 10)))
        let inputs = await controller.finish(owner: 1)
        var images: [Data] = []
        for input in inputs { if let jpeg = input.imageJPEG { images.append(jpeg) } }
        #expect(images == [Data([1]), Data([2])])
        await controller.settle(owner: 1, handedOver: true)
        #expect(shots.take() == Data([2])) // 只带得下一张:最后截的
        #expect(shots.take() == nil)
    }

    @Test("交出去了没人取(这句话没引发任何观察):下一批开始时槽清空,图不留给不相干的任务")
    func beginClearsStaleScreenshot() async {
        let surface = Surface()
        let shots = PointingScreenshots()
        let controller = make(surface, screenshots: shots) { _ in
            ResolvedPointing(target: nil, point: .zero, region: self.region, imageJPEG: self.jpeg)
        }
        await controller.begin(.voice(owner: 1))
        surface.onToolbarTap?(.screenshot)
        surface.onGestureBegan?()
        surface.onGesture?(.screenshot(region))
        _ = await controller.finish(owner: 1)
        await controller.settle(owner: 1, handedOver: true)
        #expect(shots.take() != nil) // 这一批正常交付
        // 没人取(主 Agent 纯文本回复、没派活):图停在槽里
        shots.publish(jpeg)
        await controller.begin(.draft(owner: 2)) // 下一批开始
        #expect(shots.take() == nil)
    }

    @Test("截图这一批没交出去(没听到内容、作废):不 publish,传感器取不到")
    func screenshotNotHandedOverStaysUnpublished() async {
        let surface = Surface()
        let shots = PointingScreenshots()
        let controller = make(surface, screenshots: shots) { _ in
            ResolvedPointing(target: nil, point: .zero, region: self.region, imageJPEG: self.jpeg)
        }
        await controller.begin(.voice(owner: 1))
        surface.onToolbarTap?(.screenshot)
        surface.onGestureBegan?()
        surface.onGesture?(.screenshot(region))
        _ = await controller.finish(owner: 1)
        await controller.settle(owner: 1, handedOver: false)
        #expect(shots.take() == nil)

        // 作废的一批:同样不交
        await controller.begin(.draft(owner: 2))
        surface.onGestureBegan?()
        surface.onGesture?(.screenshot(region))
        await controller.cancel(owner: 2)
        #expect(shots.take() == nil)
    }

    @Test("打字那路交出(handOverNow / sendPointing)不进单格槽:图已随消息当附件;语音那路的 settle 照旧交(ADR-0049 第三轮)")
    func handOverDoesNotPublishSettleDoes() async {
        let surface = Surface()
        let shots = PointingScreenshots()
        let controller = make(surface, screenshots: shots) { gesture in
            ResolvedPointing(target: nil, point: gesture.anchor, region: self.region, imageJPEG: self.jpeg)
        }
        // 打字那路:装图钉截一张,发送交出——槽是空的
        await controller.begin(.draft(owner: 1))
        surface.onToolbarTap?(.screenshot)
        surface.onGestureBegan?()
        surface.onGesture?(.screenshot(region))
        _ = await controller.finish(owner: 1)
        controller.handOverNow(owner: 1)
        #expect(shots.take() == nil)
        // 同样走 settleNow 的 AppEnvironment.sendPointing(打字那路):一样不进槽
        await controller.begin(.draft(owner: 2))
        surface.onToolbarTap?(.screenshot)
        surface.onGestureBegan?()
        surface.onGesture?(.screenshot(region))
        _ = await controller.finish(owner: 2)
        controller.settleNow(owner: 2, handedOver: true)
        #expect(shots.take() == nil)
        // 语音那路:settle(handedOver: true) 照旧把最后一张交进槽
        await controller.begin(.voice(owner: 3))
        surface.onToolbarTap?(.screenshot)
        surface.onGestureBegan?()
        surface.onGesture?(.screenshot(region))
        _ = await controller.finish(owner: 3)
        await controller.settle(owner: 3, handedOver: true)
        #expect(shots.take() == jpeg)
    }

    @Test("截图没截出来(范围定下了、图没截到):输入带范围不带图,消息写得明白")
    func screenshotWithoutImage() async {
        let surface = Surface()
        let shots = PointingScreenshots()
        let controller = make(surface, screenshots: shots) { _ in
            ResolvedPointing(target: nil, point: CGPoint(x: 400, y: 350), region: self.region, imageJPEG: nil)
        }
        await controller.begin(.voice(owner: 1))
        surface.onToolbarTap?(.screenshot)
        surface.onGestureBegan?()
        surface.onGesture?(.screenshot(region))
        let inputs = await controller.finish(owner: 1)
        #expect(inputs == [PointingInput(tool: .screenshot, point: CGPoint(x: 400, y: 350),
                                         target: nil, region: region, imageJPEG: nil)])
        await controller.settle(owner: 1, handedOver: true)
        #expect(shots.take() == nil) // 没截到:没有图可交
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
        #expect(drag.region == region && drag.imageJPEG == jpeg && drag.targets.first?.element == nil)
        #expect(drag.targets.first?.anchor == CGPoint(x: region.maxX, y: region.maxY))
        #expect(await seen.last == region)
        // 单击点下窗口:取整窗
        let tap = await PointingResolving.resolveScreenshot(
            .screenshotWindow(CGPoint(x: 100, y: 100)), windowBounds: { _ in windowFrame },
            displayFrame: { _ in wholeScreen }, capture: capture)
        #expect(tap.region == windowFrame && tap.imageJPEG == jpeg)
        #expect(tap.targets.first?.anchor == CGPoint(x: 100, y: 100)) // 点窗口的锚点还是那一点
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
        #expect(nothing.region == nil && nothing.imageJPEG == nil && nothing.targets.first?.anchor == CGPoint(x: 100, y: 100))
    }

    // MARK: - 圈选只取图(ADR-0049 第三轮真机反馈)

    @Test("圈选取图:外接矩形走了 capture,region 与那张图都带上;落点是环的重心,不认元素")
    func resolveLassoCropCaptures() async {
        let loop = [CGPoint(x: 0, y: 0), CGPoint(x: 300, y: 0), CGPoint(x: 300, y: 200), CGPoint(x: 0, y: 200)]
        let seen = RectLog()
        let cropped = await PointingResolving.resolveLassoCrop(loop, capture: { rect in
            await seen.record(rect)
            return self.jpeg
        })
        #expect(await seen.last == CGRect(x: 0, y: 0, width: 300, height: 200)) // 外接矩形原样
        #expect(cropped.targets.first?.element == nil && cropped.region == CGRect(x: 0, y: 0, width: 300, height: 200))
        #expect(cropped.imageJPEG == jpeg)
        #expect(cropped.targets.first?.anchor == CGPoint(x: 150, y: 100)) // 环的重心
        // 太小的圈:撑到 64 点见方再截(重心是环各点的平均)
        let tiny = [CGPoint(x: 100, y: 100), CGPoint(x: 110, y: 100), CGPoint(x: 110, y: 110), CGPoint(x: 100, y: 110)]
        let grown = await PointingResolving.resolveLassoCrop(tiny, capture: { _ in self.jpeg })
        #expect(grown.region == CGRect(x: 105 - 32, y: 105 - 32, width: 64, height: 64))
        #expect(grown.targets.first?.anchor == CGPoint(x: 105, y: 105))
    }

    @Test("圈选截不出图(capture 返回 nil):带范围不带图,不崩;空笔画只有重心")
    func resolveLassoCropWithoutImage() async {
        let loop = [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0), CGPoint(x: 100, y: 100), CGPoint(x: 0, y: 100)]
        let failed = await PointingResolving.resolveLassoCrop(loop, capture: { _ in nil })
        #expect(failed.targets.first?.element == nil && failed.region == CGRect(x: 0, y: 0, width: 100, height: 100))
        #expect(failed.imageJPEG == nil && failed.targets.first?.anchor == CGPoint(x: 50, y: 50))
        let empty = await PointingResolving.resolveLassoCrop([], capture: { _ in self.jpeg })
        #expect(empty.region == nil && empty.imageJPEG == nil)
    }

    @Test("圈选这一批不登记代号(只取图不查元素);图钉照旧登记;记号的 x 点了撤这一处并报给订阅方")
    func lassoBatchSkipsPinsAndMarkerRemoveWiresThrough() async {
        let surface = Surface()
        let probes = Probes()
        let controller = make(surface, Keys(), probes: probes)
        var removed: (owner: UInt64, ordinal: Int)?
        controller.onPointedRemoved = { owner, order in removed = (owner, order) }
        await controller.begin(.draft(owner: 1))
        surface.onToolbarTap?(.lasso)
        surface.onGestureBegan?()
        surface.onGesture?(.lasso(loop))
        let inputs = await controller.finish(owner: 1)
        #expect(inputs.count == 1 && inputs.first?.target == nil)
        #expect(probes.begun.isEmpty) // 圈选不查元素:不占号
        await controller.settle(owner: 1, handedOver: true)
        #expect(probes.dropped == [1])
        // 记号的 x:控制器撤这一处,撤成后报订阅方(对话窗口去块)
        await controller.begin(.draft(owner: 2))
        surface.onToolbarTap?(.pin)
        surface.onGestureBegan?()
        surface.onGesture?(.pin(at))
        await TestWaits.untilOnMain { surface.markers.count == 2 }
        surface.onMarkerRemove?(2, 2) // 序号跨批单调:这一批这一处是第 2 号
        await TestWaits.untilOnMain { removed?.owner == 2 && removed?.ordinal == 2 }
        #expect(surface.markers.isEmpty && surface.log.contains("remove(2)"))
        await controller.cancel(owner: 2)
    }
}
