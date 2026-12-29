import CoreGraphics
import EventCore
import Foundation
import ScreenContext
import Testing
import TestWaits
@testable import Session
@testable import Vela

/// 打字入口带指向(ADR-0049):事件体带 `said`、「用户说」+「用户指了」;列表里仍显示原话;
/// 手机来路不带。交出次序:hold → 同步交出 → 才发(图随消息当附件,不走单格槽——ADR-0049 第三轮真机反馈)
@MainActor
@Suite("打字带指向", .timeLimit(.minutes(1)))
struct TypedSaidTests {
    private let 指了 = [PointingInput(tool: .pin, point: CGPoint(x: 10, y: 20),
                                    target: PointedElement(ref: "e1", role: "AXButton", label: "删除", appName: "备忘录"))]

    @Test("带 said 的事件体含 said;攒着没发的那行只显示原话")
    func saidGoesIntoBody() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        let entries = InputEntries(hub: hub)
        entries.open()
        let said = PointingMessage.render(transcript: "把这个删了", pointed: 指了)
        entries.typed("把这个删了", said: said)
        #expect(await TestWaits.untilOnMain { (try? store.events(ofType: "input.typed").events.count) == 1 })
        let event = try #require(store.events(ofType: "input.typed").events.first)
        let fields = MainAgentPort.fields(event.body)
        #expect(fields["said"] == said)
        #expect(fields["said"]?.contains("用户指了") == true)
        #expect(fields["said"]?.contains("[e1]") == true)
        // 列表里是原话,不是渲染后的正文:入口那行带的是 text 字段
        let heldFeed = ChatFeed()
        let held = InputEntries(hub: EventHub(store: .inMemory(), routes: BuiltinRoutes.table), feed: heldFeed)
        held.typed("把这个删了", said: said) // 没开:先攒着,「待发送」行显示原话
        #expect(heldFeed.messages.map(\.kind) == [.user("把这个删了", .text)])
    }

    @Test("不带 said 只有原话;手机来路不带 said")
    func noSaidByDefault() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        let entries = InputEntries(hub: hub)
        entries.open()
        entries.typed("窗口打的一句")
        entries.typed("手机说的一句", via: InputEntries.phoneVia)
        #expect(await TestWaits.untilOnMain { (try? store.events(ofType: "input.typed").events.count) == 2 })
        let stored = try #require(store.events(ofType: "input.typed").events)
        for event in stored {
            #expect(MainAgentPort.fields(event.body)["said"] == nil)
        }
    }

    @Test(".person 正文含「用户指了」,列表显示(display)仍是原话;不带 said 只有「用户说」")
    func personCarriesSaid() {
        let said = PointingMessage.render(transcript: "把这个删了", pointed: 指了)
        let with = MainAgentInput.person(id: "e1", source: .text, transcript: "把这个删了", said: said)
        #expect(with.text.contains("用户指了"))
        #expect(with.text.contains("用户说:「把这个删了」"))
        #expect(with.display == "把这个删了")
        let without = MainAgentInput.person(id: "e2", source: .text, transcript: "把这个删了")
        #expect(without.text.contains("用户说:「把这个删了」"))
        #expect(!without.text.contains("用户指了"))
        #expect(without.display == "把这个删了")
    }

    @Test("上屏与回读只显示原话:打字来源的正文带「用户指了」段时取原话逻辑切得掉")
    func feedSaidRoundtrip() throws {
        let said = PointingMessage.render(transcript: "打开日历", pointed: 指了)
        #expect(ChatFeed.said(in: said) == "打开日历")
        #expect(ChatFeed.said(in: "用户说:「就这一句」") == "就这一句")
        #expect(ChatFeed.said(in: "不是那个格式") == nil)
    }

    // MARK: 叫醒观察的标记(ADR-0051)

    @Test("语音那路:带指点的事件体才带 said(said 在不在 = 带没带指向);转成输入标出 pointed")
    func utteranceSaidOnlyWhenPointed() async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        let entries = InputEntries(hub: hub)
        entries.open()
        entries.utterance(CapturedUtterance(transcript: "把这个删了", said: PointingMessage.render(transcript: "把这个删了", pointed: 指了),
                                            selection: "", pointedCount: 1, pointedRefs: ["e1"], pointedOwner: 3))
        entries.utterance(CapturedUtterance(transcript: "普通一句", said: "用户说:「普通一句」", selection: "", pointedCount: 0))
        #expect(await TestWaits.untilOnMain { (try? store.events(ofType: "input.utterance").events.count) == 2 })
        let events = try #require(store.events(ofType: "input.utterance").events)
        let fields = events.map { MainAgentPort.fields($0.body) }
        #expect(fields[0]["said"]?.contains("用户指了") == true)
        #expect(fields[1]["said"] == nil)
        // 正文照旧:「用户说」单独成篇,没有指向段
        let plain = MainAgentInput.person(id: "e2", source: .voice, transcript: "普通一句", said: fields[1]["said"])
        #expect(!plain.pointed && !plain.text.contains("用户指了"))
        let pointed = MainAgentInput.person(id: "e1", source: .voice, transcript: "把这个删了", said: fields[0]["said"])
        #expect(pointed.pointed && pointed.text.contains("[e1]"))
    }

    /// 代替覆盖窗与工具栏的空壳(照上面 handoverBeforeSend 的假件)
    private func makeController(screenshots: PointingScreenshots? = nil) -> PointingController {
        PointingController(surface: Surface(), keys: Keys(), resolver: .init(
            begin: { _ in }, drop: { _ in },
            resolve: { _, _ in ResolvedPointing(target: nil, point: .zero, region: nil, imageJPEG: nil) }),
        screenshots: screenshots)
    }

    @Test("打字那路钉住时记下所指的应用(ADR-0051):带 ref 的查出来;放掉清空")
    func sendPointingRecordsPointedApp() {
        let notes = FrontmostApp(pid: 55, localizedName: "备忘录", bundleID: "com.apple.Notes")
        let box = PointedAppBox()
        var released: [UInt64] = []
        let pins = PointingPins(release: { released.append($0) }, appOfRef: { $0 == "e1" ? notes : nil }, pointedApp: box)
        let batch = DraftPointingBatch(owner: 3, inputs: [
            PointingInput(tool: .pin, point: CGPoint(x: 1, y: 2),
                          target: PointedElement(ref: "e1", role: "AXButton", label: "删除", appName: "备忘录")),
            PointingInput(tool: .screenshot, point: .zero, target: nil, region: CGRect(x: 0, y: 0, width: 8, height: 8)),
        ])
        _ = AppEnvironment.sendPointing(batch, transcript: "点它", pins: pins, pointing: makeController())
        #expect(box.value == notes) // 第一个带 ref 的指向
        pins.releaseIfSettled(mainRunning: false, tasksInFlight: false, entriesDrained: true)
        #expect(box.value == nil && released == [3])
    }

    // MARK: 交出次序

    /// 代替覆盖窗与工具栏(照 PointingControllerTests 的假件)
    private final class Surface: PointingSurfacing {
        var onGesture: (@MainActor (PointingGesture) -> Void)?
        var onGestureBegan: (@MainActor () -> Void)?
        var onToolbarTap: (@MainActor (PointingTool) -> Void)?
        var onCapsuleClose: (@MainActor () -> Void)?
        var onMarkerRemove: (@MainActor (_ owner: UInt64, _ ordinal: Int) -> Void)?
        func begin(_ options: PointingBatchOptions) {}
        func retakeArm(_ options: PointingBatchOptions) {}
        func end(owner: UInt64) {}
        func endToolbar() {}
        func endAll() {}
        func setLoaded(_ tool: PointingTool?) {}
        func show(marker: PointingMarker) {}
        func remove(_ ordinal: Int) {}
        func cancelGesture() {}
    }

    private final class Keys: PointingKeySourcing {
        var onDown: (@MainActor (PointingTool) -> Void)?
        var onUp: (@MainActor (PointingTool) -> Void)?
        func install() {}
        func setActive(_ active: Bool) {}
    }

    @Test("调用序:hold → 这一批交出 → 正文给出;发送链同步不等调度,都有附件名时不进单格槽")
    func handoverBeforeSend() async throws {
        let shots = PointingScreenshots()
        let surface = Surface()
        let jpeg = Data([1, 2, 3])
        let region = CGRect(x: 0, y: 0, width: 640, height: 400)
        let controller = PointingController(surface: surface, keys: Keys(), resolver: .init(
            begin: { _ in }, drop: { _ in },
            resolve: { _, _ in ResolvedPointing(target: nil, point: .zero, region: region, imageJPEG: jpeg) }),
        screenshots: shots)
        var pointed: PointingInput?
        controller.onPointed = { _, _, input in pointed = input }
        await controller.begin(.draft(owner: 3))
        controller.arm(.screenshot) // 没装填按下不算手势:先装上
        surface.onGestureBegan?() // 先记「正在做」,手势才被收
        surface.onGesture?(.screenshot(region)) // 一笔截图:查找立即落定(假 resolve)
        #expect(await TestWaits.untilOnMain { pointed != nil })
        // 交出之前槽是空的:图必须等这一批跟着话交出去
        #expect(shots.take() == nil)
        var released: [UInt64] = []
        let pins = PointingPins(release: { released.append($0) })
        let batch = DraftPointingBatch(owner: 3, inputs: [try #require(pointed)], imageNames: ["指点1.jpg"]) // 图存成了附件
        let said = AppEnvironment.sendPointing(batch, transcript: "看这块", pins: pins, pointing: controller)
        // sendPointing 返回即三步都做完:正文带「用户指了」,这一批已按归属钉住(全收尾才放);
        // 全存成了附件:图随消息当附件,行末写名字,不进单格槽(ADR-0049 第三轮真机反馈)
        #expect(said.contains("用户指了") && said.contains("640×400"))
        #expect(said.contains("图:指点1.jpg"))
        #expect(shots.take() == nil)
        #expect(released.isEmpty)
        pins.releaseIfSettled(mainRunning: false, tasksInFlight: false, entriesDrained: true)
        #expect(released == [3])
    }

    // MARK: 有图没存成附件的退回单格槽(ADR-0049 第三轮评审)

    @Test("有图、没附件名 → 最后没存成的一张退回单格槽(存盘失败、或发送时后台存盘还没落定,正文那句才不失实)")
    func unattachedImageFallsBackToSlot() {
        let shots = PointingScreenshots()
        let noName = PointingInput(tool: .screenshot, point: .zero, target: nil,
                                   region: CGRect(x: 0, y: 0, width: 4, height: 4), imageJPEG: Data([1]))
        let named = PointingInput(tool: .screenshot, point: .zero, target: nil,
                                  region: CGRect(x: 0, y: 0, width: 8, height: 8), imageJPEG: Data([2]))
        // 第一张没存成附件、第二张存成了:退回的是第一张(不是这一批最后截的那张——settleNow 的返回值不分存没存成)
        let batch = DraftPointingBatch(owner: 3, inputs: [noName, named], imageNames: ["", "指点2.jpg"])
        var released: [UInt64] = []
        let pins = PointingPins(release: { released.append($0) })
        let said = AppEnvironment.sendPointing(batch, transcript: "看这两块", pins: pins,
                                               pointing: makeController(screenshots: shots))
        #expect(shots.take() == Data([1]))
        #expect(shots.take() == nil) // 只退最后没存成的一张
        // 正文照现状:存成了的行末写「图:…」,结尾说明随消息的附图(渲染不随本次改)
        #expect(said.contains("图:指点2.jpg"))
        #expect(said.contains("附图是用户指的那一块的画面"))
        pins.releaseIfSettled(mainRunning: false, tasksInFlight: false, entriesDrained: true)
        #expect(released == [3])
    }
}
