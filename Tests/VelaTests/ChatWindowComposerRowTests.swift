import AgentCore
import AppKit
import HotkeyCenter
import Provider
import ScreenContext
import SwiftUI
import Testing
@testable import Session
@testable import Vela

/// 输入卡片底排(docs/design/chat-window.md「输入卡片」):附件、权限档、模型 · 强度、话筒与发送的组合按钮
@MainActor
@Suite("对话窗口输入卡片底排", .windowTurn, .serialized, .timeLimit(.minutes(3)))
struct ChatWindowComposerRowTests {
    private nonisolated static let widths: [CGFloat] = [360, 440]
    private static let name = "glm-5.3-flash"
    static let config = ModelConfig(providers: [
        ModelProvider(id: "z", name: "智谱", address: ModelEndpoint.defaultText, models: [
            ModelEntry(id: name, seesImages: true, contextWindow: 1_000_000, maxOutputTokens: 32_768),
            ModelEntry(id: "glm-5.3", seesImages: false, contextWindow: 200_000, maxOutputTokens: 32_768),
        ]),
        ModelProvider(id: "o", name: "别家", address: "https://api.example.com/v1", models: [
            ModelEntry(id: "other-model", seesImages: true, contextWindow: 128_000, maxOutputTokens: 4_096),
        ]),
    ], decision: ModelRef(provider: "z", model: name))

    /// 换成别的决策模型(nil = 没选)
    private static func config(deciding model: ModelRef?) -> ModelConfig {
        ModelConfig(providers: config.providers, decision: model)
    }

    private final class Sent {
        var texts: [String] = []
        var models: [ModelRef] = []
        var settingsOpened = 0
    }

    private struct Row {
        let probe: ChatWindowApprovalProbe
        let voice: ChatVoiceInput
        let info: ComposerModelInfo
        let defaults: UserDefaults
        let sent: Sent
    }

    /// 开一扇接着模型信息与语音输入的窗:念完识别成「打开日历」,接进草稿
    private func withRow(width: CGFloat = 440, _ body: @MainActor (Row) async throws -> Void) async throws {
        let suite = "vela.tests.composerRow.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let info = ComposerModelInfo(defaults: defaults)
        info.update(Self.config)
        let sent = Sent()
        info.pickModel = { sent.models.append($0) }
        info.openSettings = { sent.settingsOpened += 1 }
        let coordinator = SessionCoordinator(dictation: AgentAssemblyTests.HoldingDictation(), agent: AgentAssemblyTests.HoldingDictation())
        final class Holder { var controller: ChatWindowController? }
        let holder = Holder()
        let voice = ChatVoiceInput(transcriber: AgentAssemblyTests.Transcriber("打开日历"), coordinator: coordinator,
                                   onText: { holder.controller?.insertDictation($0) }, onError: { _ in })
        try await ChatWindowApprovalProbe.run(size: NSSize(width: width, height: 580), voice: voice, modelInfo: info,
                                              onSend: { text, _, _ in sent.texts.append(text) }) { probe in
            holder.controller = probe.controller
            #expect(await probe.settles { probe.item("语音输入") != nil && probe.item("发送") != nil })
            try await body(Row(probe: probe, voice: voice, info: info, defaults: defaults, sent: sent))
        }
    }

    private func model(in probe: ChatWindowApprovalProbe) -> ChatWindowApprovalProbe.Item? { probe.item("模型") }

    private func permission(in probe: ChatWindowApprovalProbe) -> ChatWindowApprovalProbe.Item? { probe.item("权限档") }

    /// 底排写了多少,从宽到窄
    enum Fit { case full, noEffort, modelIcon, icons }

    /// 屏上正是这一档:两粒都与那一档单独摆时一样宽,没有被挤、没有截断
    private func shows(_ fit: Fit, _ row: Row) -> Bool {
        guard let permission = permission(in: row.probe)?.frame.width, let model = model(in: row.probe)?.frame.width else { return false }
        func width(_ label: SelectorLabel) -> CGFloat { NSHostingView(rootView: label).fittingSize.width }
        let mode = row.probe.permissions.mode
        let permissionLabel = SelectorLabel(symbol: PermissionOptionsMenu.symbol(for: mode), title: fit == .icons ? nil : mode.title)
        let modelLabel = switch fit {
        case .full: SelectorLabel(symbol: nil, title: Self.name, detail: row.info.effortTitle)
        case .noEffort: SelectorLabel(symbol: nil, title: Self.name)
        case .modelIcon, .icons: SelectorLabel(symbol: "cpu")
        }
        // 单独量的没挂在窗口上,按 1 倍屏取整,会差不到 1.5;相邻两档差 20 以上
        return abs(permission - width(permissionLabel)) <= 1.5 && abs(model - width(modelLabel)) <= 1.5
    }

    @Test("底排读得到模型与强度;换强度、换模型当场跟着变;不是智谱只有模型名")
    func modelFollowsChanges() async throws {
        try await withRow { row in
            let probe = row.probe
            #expect(await probe.settles { model(in: probe)?.value == "glm-5.3-flash,思考强度低" })
            row.defaults.set("max", forKey: ModelPreferences.effortKey)
            #expect(await probe.settles { model(in: probe)?.value == "glm-5.3-flash,思考强度最大" })
            row.defaults.set("乱写", forKey: ModelPreferences.effortKey)
            #expect(await probe.settles { model(in: probe)?.value == "glm-5.3-flash,思考强度低" })
            row.info.update(Self.config(deciding: ModelRef(provider: "o", model: "other-model")))
            #expect(await probe.settles { model(in: probe)?.value == "other-model" })
            row.info.update(Self.config(deciding: nil))
            #expect(await probe.settles { model(in: probe)?.value == "未选择模型" })
        }
    }

    @Test("放得下就写全,放不下依次省强度、模型收成图标、权限档也收成图标", arguments: [
        // 底排多了 30pt 的「指点」按钮(ADR-0049):同一档的窗宽整体让出 38
        (794, PermissionMode.autoApprove, "max", Fit.full),
        (478, .standard, "low", .full),
        (478, .standard, "max", .noEffort),
        (478, .autoApprove, "low", .noEffort),
        (398, .standard, "low", .modelIcon),
        (398, .autoApprove, "low", .icons),
    ] as [(CGFloat, PermissionMode, String, Fit)])
    func fits(width: CGFloat, mode: PermissionMode, effort: String, fit: Fit) async throws {
        try await withRow(width: width) { row in
            row.probe.permissions.select(mode)
            row.defaults.set(effort, forKey: ModelPreferences.effortKey)
            // 收起来的,读屏照样念得出是哪一档、哪个模型、什么强度
            #expect(await row.probe.settles {
                permission(in: row.probe)?.value == mode.title
                    && model(in: row.probe)?.value == "glm-5.3-flash,思考强度\(ComposerCommands.effortLabel(effort))" && shows(fit, row)
            }, "\(row.probe.items.map { "\($0.text) \($0.frame)" })")
        }
    }

    @Test("拖窄再拖宽:收起来的回得来,发送那一粒始终一样宽")
    func resizing() async throws {
        try await withRow(width: 700) { row in
            let probe = row.probe
            #expect(await probe.settles { shows(.full, row) })
            let send = try #require(probe.item("发送")).frame.width
            for (width, fit) in [(CGFloat(400), Fit.modelIcon), (700, .full)] {
                probe.window.setContentSize(NSSize(width: width, height: 580))
                #expect(await probe.settles { shows(fit, row) })
                #expect(try #require(probe.item("发送")).frame.width == send)
            }
        }
    }

    @Test("点模型出下拉单:按供应商列模型,下面是强度;点一行就换、随即收起")
    func pickFromMenu() async throws {
        try await withRow { row in
            let probe = row.probe
            try await probe.clickWhenReady("模型")
            #expect(await probe.settles { probe.item("别家") != nil })
            let texts = probe.items.map(\.text)
            let shown = ["智谱", "glm-5.3-flash", "glm-5.3", "别家", "other-model", "思考强度", "低", "高", "最大"]
            #expect(shown.compactMap { texts.firstIndex(of: $0) } == shown.compactMap { texts.firstIndex(of: $0) }.sorted())
            #expect(shown.allSatisfy(texts.contains), "\(texts)")
            try await probe.clickWhenReady("other-model")
            #expect(await probe.settles { probe.item("别家") == nil })
            #expect(row.sent.models == [ModelRef(provider: "o", model: "other-model")])

            try await probe.clickWhenReady("模型")
            try await probe.clickWhenReady("最大")
            #expect(await probe.settles { model(in: probe)?.value == "glm-5.3-flash,思考强度最大" && probe.item("别家") == nil })
            #expect(row.defaults.string(forKey: ModelPreferences.effortKey) == "max")
            #expect(row.sent.models.count == 1)
        }
    }

    @Test("一个模型都没有:点它去设置页,不出空的下拉单")
    func noModels() async throws {
        try await withRow { row in
            let probe = row.probe
            row.info.update(ModelConfig())
            #expect(await probe.settles { model(in: probe)?.value == "未选择模型" })
            try await probe.clickWhenReady("模型")
            #expect(await probe.settles { row.sent.settingsOpened == 1 })
            #expect(probe.item("思考强度") == nil)
        }
    }

    @Test("悬停提示写全:模型、强度、怎么换")
    func modelHint() {
        let suite = "vela.tests.composerRow.hint.\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let info = ComposerModelInfo(defaults: UserDefaults(suiteName: suite)!)
        #expect(info.hint == "还没有模型。点开去设置里添加")
        info.update(Self.config)
        #expect(info.hint == "模型 glm-5.3-flash,思考强度低。点开切换")
        info.update(Self.config(deciding: ModelRef(provider: "o", model: "other-model")))
        #expect(info.hint == "模型 other-model。点开切换")
        info.update(Self.config(deciding: nil))
        #expect(info.hint == "未选择模型。点开选一个")
    }

    @Test("次序:附件、权限档、模型、话筒、发送,横坐标与读屏一致,互不重叠", arguments: widths)
    func order(width: CGFloat) async throws {
        try await withRow(width: width) { row in
            let probe = row.probe
            #expect(await probe.settles { model(in: probe) != nil })
            let found = [probe.item("添加附件"), permission(in: probe), model(in: probe), probe.item("语音输入"), probe.item("发送")]
            let items = try found.map { try #require($0) }
            for (left, right) in zip(items, items.dropFirst()) {
                #expect(left.frame.maxX <= right.frame.minX, "\(left.text) \(left.frame) \(right.text) \(right.frame)")
                #expect(abs(left.frame.midY - right.frame.midY) <= 2)
            }
            let texts = probe.items.map(\.text)
            let order = items.compactMap { texts.firstIndex(of: $0.text) }
            #expect(order == order.sorted() && order.count == items.count, "\(texts)")
            let margin = ChatStyle.composerMargin + ChatStyle.composerInset
            #expect(abs(items[0].frame.minX - margin) <= 1)
            #expect(abs(items[4].frame.maxX - (width - margin)) <= 1)
        }
    }

    @Test("录音前、录音中、识别完:整粒按钮与左边的邻居一点不挪", arguments: widths)
    func nothingMoves(width: CGFloat) async throws {
        try await withRow(width: width) { row in
            let probe = row.probe
            @MainActor func neighbours() throws -> [CGRect] {
                [try #require(probe.item("添加附件")).frame, try #require(permission(in: probe)).frame]
            }
            @MainActor func whole() throws -> CGRect {
                try #require(probe.item("语音输入")).frame.union(try #require(probe.item("发送")).frame)
            }
            let before = (try neighbours(), try whole(), model(in: probe)?.frame)
            row.voice.toggle()
            #expect(await probe.settles { probe.item("停止录音并识别") != nil })
            #expect(await probe.settles { probe.item("语音输入") == nil && probe.item("发送") == nil }, "录音中是一个按钮:\(probe.items.map(\.text))")
            let stop = try #require(probe.item("停止录音并识别")).frame
            #expect(abs(stop.minX - before.1.minX) <= 0.5 && abs(stop.maxX - before.1.maxX) <= 0.5 && stop.height == before.1.height,
                    "\(stop) \(before.1)")
            #expect(try neighbours() == before.0)
            #expect(model(in: probe)?.frame == before.2)
            row.voice.toggle()
            #expect(await probe.settles { row.voice.phase == .idle && probe.item("发送") != nil })
            #expect(try neighbours() == before.0)
            #expect(try whole() == before.1)
        }
    }

    @Test("录音中点左头、点右头都是停止,草稿没有发出去", arguments: [0.1, 0.9])
    func bothEndsStop(at fraction: Double) async throws {
        try await withRow { row in
            let probe = row.probe
            probe.controller.input.draft = "帮我"
            row.voice.toggle()
            #expect(await probe.settles { probe.item("停止录音并识别") != nil })
            let stop = try #require(probe.item("停止录音并识别"))
            let spot = CGRect(x: stop.frame.minX + stop.frame.width * fraction - 1, y: stop.frame.midY - 1, width: 2, height: 2)
            probe.click(.init(text: stop.text, frame: spot, isEnabled: true))
            #expect(await probe.settles { row.voice.phase == .idle && probe.controller.input.draft == "帮我打开日历" })
            #expect(row.sent.texts.isEmpty)
        }
    }

    @Test("识别刚完时点发送不接;过了宽限点得动")
    func graceAfterTranscribing() async throws {
        try await withRow { row in
            let probe = row.probe
            row.voice.toggle()
            #expect(await probe.settles { probe.item("停止录音并识别") != nil })
            probe.click(try #require(probe.item("停止录音并识别")))
            #expect(await probe.settles { row.voice.phase == .idle && probe.item("发送") != nil })
            probe.click(try #require(probe.item("发送")))
            #expect(row.sent.texts.isEmpty)
            try await probe.clickWhenReady("发送")
            #expect(await probe.settles { row.sent.texts == ["打开日历"] })
        }
    }

    @Test("没字时发送点不了、话筒点得动")
    func emptyDraft() async throws {
        try await withRow { row in
            let probe = row.probe
            #expect(await probe.settles { probe.item("语音输入")?.isEnabled == true && probe.item("发送")?.isEnabled == false })
            try await probe.clickWhenReady("语音输入")
            #expect(await probe.settles { row.voice.phase == .recording })
            row.voice.toggle()
            #expect(await probe.settles { row.voice.phase == .idle })
        }
    }

    // MARK: 指点(ADR-0049)

    /// 假的收指向那路:覆盖窗与工具栏的语义不重要,这里只看开批、装填、放钉;真控制器接进发送链的用例给 `screenshots`
    private func fakePointing(_ surface: PointingControllerTests.Surface = PointingControllerTests.Surface(),
                              drop: @escaping @MainActor (UInt64) -> Void = { _ in },
                              screenshots: PointingScreenshots? = nil) -> PointingController {
        PointingController(surface: surface, keys: PointingControllerTests.Keys(), resolver: .init(
            begin: { _ in }, drop: drop,
            resolve: { gesture, _ in
                ResolvedPointing(target: PointedElement(ref: "e1", role: "AXButton", label: "删除", appName: "备忘录"), point: gesture.anchor)
            }),
        screenshots: screenshots)
    }

    @Test("「指点」按钮与下拉:三行各带说明;选中一件装填(批开了、窗口临时提到浮窗级),再点卸下(层级恢复);审批卡盖住时随卡片隐去")
    func pointingEntry() async throws {
        let surface = PointingControllerTests.Surface()
        var dropped: [UInt64] = []
        let pointing = fakePointing(surface, drop: { dropped.append($0) })
        try await ChatWindowApprovalProbe.run(pointing: pointing, nextOwner: { 7 }) { probe in
            await probe.settles { probe.item("指点") != nil }
            #expect(probe.controller.input.pointingOwner == nil) // 号在第一次为草稿装填时领,不是开窗时
            try await probe.clickWhenReady("指点")
            // 下拉三行,每行 = 工具图标 + 名称 + 一句说明
            // 行的读屏标签是「名称, 说明」连在一起
            let rows = ["图钉, 点一下,知道要指的是哪个控件时用", "圈选, 围着它画一圈,说不清是哪个控件时用",
                        "截图, 拖个框或点一下窗口,想让 Vela 看这块画面时用"]
            #expect(await probe.settles { rows.allSatisfy { probe.item($0) != nil } }, "\(probe.items.map(\.text))")
            try await probe.clickWhenReady("图钉, 点一下,知道要指的是哪个控件时用")
            #expect(await probe.settles { probe.controller.input.armedTool == .pin && probe.controller.input.pointingOwner == 7 })
            #expect(surface.log.contains("begin(7,toolbar=on,keys=off)"), "\(surface.log.joined())") // 对话窗口那路:工具栏浮出、工具键不上
            #expect(probe.window.level == .floating) // 装填时临时提到覆盖窗之上
            #expect(surface.log.contains("raiseToolbar")) // 提层之后工具栏再置前一次,浮条才压得住窗口
            try await probe.clickWhenReady("指点") // 装填中再点 = 卸下
            #expect(await probe.settles { probe.controller.input.armedTool == nil && probe.window.level == .normal })
            #expect(dropped.isEmpty) // 卸下不放钉:钉到这件事做完
            // 审批卡盖住输入卡片:按钮随卡片一起隐去
            _ = await probe.ask("t-point")
            #expect(await probe.settles { probe.item("指点") == nil })
        }
    }

    @Test("「重新开始对话」作废草稿批:放钉、清块、号置空、层级恢复(置顶的回 pinnedLevel)")
    func startOverCancelsDraftBatch() async throws {
        var dropped: [UInt64] = []
        let pointing = fakePointing(drop: { dropped.append($0) })
        try await ChatWindowApprovalProbe.run(pointing: pointing, nextOwner: { 7 }) { probe in
            let controller = probe.controller
            controller.pin.toggle()
            #expect(await probe.settles { probe.window.level == ChatWindowController.pinnedLevel })
            try await probe.clickWhenReady("指点")
            try await probe.clickWhenReady("圈选, 围着它画一圈,说不清是哪个控件时用")
            #expect(await probe.settles { controller.input.armedTool == .lasso })
            controller.input.addPointed(PointingInput(tool: .pin, point: .zero,
                                                      target: PointedElement(ref: "e1", role: "AXButton", label: "删除", appName: "备忘录")),
                                        ordinal: 1)
            await probe.settles { probe.item("第 1 处指向:button「删除」") != nil }
            // 「重新开始对话」两条路(菜单与 /new)汇到 AppEnvironment.startOverAgent,开头作废草稿批(接线见该函数)
            await controller.discardDraftPointing()
            #expect(await probe.settles {
                controller.input.pointed.isEmpty && controller.input.pointingOwner == nil
                    && controller.input.armedTool == nil && probe.window.level == ChatWindowController.pinnedLevel
            })
            #expect(dropped == [7]) // cancel 按归属当场放钉
        }
    }

    /// 手势做一笔(假 resolve 立即落定):图钉认出元素,截图带范围与那张图
    private func gesture(_ surface: PointingControllerTests.Surface, _ gesture: PointingGesture) {
        surface.onGestureBegan?() // 先记「正在做」,手势才被收
        surface.onGesture?(gesture)
    }

    @Test("装填中发送:装填卸下、覆盖窗收走、记号清掉、层级回原样、Esc 让出还回;这一批按交出收(截图槽落定)")
    func sendHandsOverArmedBatch() async throws {
        let surface = PointingControllerTests.Surface()
        let shots = PointingScreenshots()
        let jpeg = Data([9, 8, 7])
        var dropped: [UInt64] = []
        // 自己造控制器:假 resolve 里截图带那张图(交出时截图槽落定,证 settleNow 跑过)
        let controller = PointingController(surface: surface, keys: PointingControllerTests.Keys(), resolver: .init(
            begin: { _ in }, drop: { dropped.append($0) },
            resolve: { gesture, _ in
                switch gesture {
                case .screenshot:
                    return ResolvedPointing(target: nil, point: gesture.anchor,
                                            region: CGRect(x: 0, y: 0, width: 30, height: 40), imageJPEG: jpeg)
                default:
                    return ResolvedPointing(target: PointedElement(ref: "e1", role: "AXButton", label: "删除", appName: "备忘录"),
                                            point: gesture.anchor)
                }
            }),
        screenshots: shots)
        try await ChatWindowApprovalProbe.run(pointing: controller, nextOwner: { 7 }) { probe in
            let input = probe.controller.input
            let yieldAtArm = SessionEscape.yieldCount // 探针的窗口不是 key,监视器多半没挂:只断言「发送后没有多出来的让出」
            try await probe.clickWhenReady("指点")
            try await probe.clickWhenReady("图钉, 点一下,知道要指的是哪个控件时用")
            #expect(await probe.settles { input.armedTool == .pin && probe.window.level == .floating })
            gesture(surface, .pin(CGPoint(x: 15, y: 25)))
            #expect(await probe.settles { input.pointed.count == 1 && probe.item("第 1 处指向:button「删除」") != nil })
            // 换截图装填,截一张带图的:交出时截图槽落定,证 settleNow 跑过(换工具走同一条 armTool 路)
            input.armTool(.screenshot)
            #expect(await probe.settles { input.armedTool == .screenshot })
            gesture(surface, .screenshot(CGRect(x: 0, y: 0, width: 30, height: 40)))
            #expect(await probe.settles { input.pointed.count == 2 })
            // 草稿打字,发送
            let view = try #require(probe.inputView)
            probe.window.makeFirstResponder(view)
            view.insertText("看这块", replacementRange: NSRange(location: NSNotFound, length: 0))
            try await probe.clickWhenReady("发送")
            #expect(await probe.settles {
                input.armedTool == nil && input.pointingOwner == nil && input.pointed.isEmpty
                    && probe.window.level == .normal
            })
            #expect(surface.log.contains("loaded=0") && surface.log.contains("end(7)") && surface.log.contains("endAll"),
                    "\(surface.log.joined())") // 卸装填、记号清掉、覆盖窗整体收走
            #expect(shots.take() == jpeg) // settleNow 在事件交出前把截图槽落定
            #expect(dropped.isEmpty) // 换装填不再重开批账:图钉那处的钉跟着批移交,归 PointingPins 持有(handoverBeforeSend 盯)
            #expect(SessionEscape.yieldCount == yieldAtArm) // Esc 让出没有残留(装填期那次配了 endYield)
        }
    }

    @Test("同一批里换工具:图钉钉一处,下拉换截图再框一块,发送时两处都在、先前钉的不退、覆盖窗收走")
    func toolSwitchWithinBatchKeepsPins() async throws {
        let surface = PointingControllerTests.Surface()
        var begun: [UInt64] = []
        var dropped: [UInt64] = []
        var sent: [(String, DraftPointingBatch?)] = []
        let pointing = PointingController(surface: surface, keys: PointingControllerTests.Keys(), resolver: .init(
            begin: { begun.append($0) }, drop: { dropped.append($0) },
            resolve: { gesture, _ in
                switch gesture {
                case .screenshot:
                    return ResolvedPointing(target: nil, point: gesture.anchor,
                                            region: CGRect(x: 0, y: 0, width: 30, height: 40), imageJPEG: Data([1]))
                default:
                    return ResolvedPointing(target: PointedElement(ref: "e1", role: "AXButton", label: "删除", appName: "备忘录"),
                                            point: gesture.anchor)
                }
            }))
        try await ChatWindowApprovalProbe.run(onSend: { text, _, batch in sent.append((text, batch)) },
                                              pointing: pointing, nextOwner: { 7 }) { probe in
            let input = probe.controller.input
            // 选图钉:第一次为草稿装填,开批、钉一处认得出的元素
            try await probe.clickWhenReady("指点")
            try await probe.clickWhenReady("图钉, 点一下,知道要指的是哪个控件时用")
            #expect(await probe.settles { input.armedTool == .pin && input.pointingOwner == 7 })
            gesture(surface, .pin(CGPoint(x: 15, y: 25)))
            #expect(await probe.settles { input.pointed.count == 1 && probe.item("第 1 处指向:button「删除」") != nil })
            #expect(begun == [7]) // 第一处要查元素的指点之前登记代号
            // 从下拉换成截图:装填中先点「指点」卸下,再点开下拉选截图;同一批,不重开批账
            try await probe.clickWhenReady("指点") // 卸下
            #expect(await probe.settles { input.armedTool == nil })
            try await probe.clickWhenReady("指点") // 开下拉
            try await probe.clickWhenReady("截图, 拖个框或点一下窗口,想让 Vela 看这块画面时用")
            #expect(await probe.settles { input.armedTool == .screenshot })
            #expect(surface.log.filter { $0.hasPrefix("begin(") } == ["begin(7,toolbar=on,keys=off)"]) // 换工具没再 begin
            gesture(surface, .screenshot(CGRect(x: 0, y: 0, width: 30, height: 40)))
            #expect(await probe.settles { input.pointed.count == 2 && probe.item("第 2 处指向:截图 30×40") != nil })
            // 发送:正文「用户指了」两处、图钉那处在前;先前钉的没在发送这一刻被退掉
            let view = try #require(probe.inputView)
            probe.window.makeFirstResponder(view)
            view.insertText("看这两处", replacementRange: NSRange(location: NSNotFound, length: 0))
            try await probe.clickWhenReady("发送")
            #expect(await probe.settles {
                input.armedTool == nil && input.pointingOwner == nil && input.pointed.isEmpty && probe.window.level == .normal
            })
            // 正文照生产路径拼(onSend 给的是草稿原话,「用户指了」由 sendTyped 用 PointingMessage.render 拼)
            let raw = try #require(sent.first?.0)
            let batch = try #require(sent.first?.1)
            #expect(batch.owner == 7 && batch.inputs.count == 2 && batch.inputs.first?.tool == .pin) // 图钉那处在前
            let text = PointingMessage.render(transcript: raw, pointed: batch.inputs)
            let pin = text.range(of: "- [e1] button「删除」(图钉)")?.lowerBound
            let shot = text.range(of: "- 截图 @(0,0) 30×40(截图)")?.lowerBound
            #expect(text.contains("用户指了") && pin != nil && shot != nil && pin! < shot!, "\(text)")
            #expect(dropped.isEmpty) // 钉没退:跟着批移交,归 PointingPins 持有,到这件事做完才放
            #expect(surface.log.contains("loaded=0") && surface.log.contains("end(7)") && surface.log.contains("endAll"),
                    "\(surface.log.joined())") // 发送后卸装填、记号清掉、覆盖窗整体收走
            #expect(surface.markers.isEmpty)
        }
    }

    @Test("单独取消双向通:浮条已选行的 x 撤掉指向块;指向块的 x 撤掉控制器那一处(记号与已选行跟着走)")
    func selectionRemovalSyncsBothWays() async throws {
        let surface = PointingControllerTests.Surface()
        var dropped: [UInt64] = []
        let pointing = fakePointing(surface, drop: { dropped.append($0) })
        try await ChatWindowApprovalProbe.run(pointing: pointing, nextOwner: { 7 }) { probe in
            let input = probe.controller.input
            // 图钉钉一处:块上草稿、号 7、序号 1(屏上记号的那个数);「已选」行跟着报
            try await probe.clickWhenReady("指点")
            try await probe.clickWhenReady("图钉, 点一下,知道要指的是哪个控件时用")
            #expect(await probe.settles { input.armedTool == .pin })
            gesture(surface, .pin(CGPoint(x: 15, y: 25)))
            #expect(await probe.settles { input.pointed.count == 1 && input.pointed[0].ordinal == 1 })
            #expect(surface.selections.last?.map(\.ordinal) == [1])
            // 浮条「已选」行的 x:控制器撤这一处,指向块跟着消失
            surface.onSelectionRemove?(1)
            #expect(await probe.settles { input.pointed.isEmpty && probe.item("第 1 处指向") == nil })
            #expect(surface.markers.isEmpty && surface.selections.last?.isEmpty == true)
            // 指向块的 x:控制器同一拍撤掉那一处,记号与「已选」行同走
            gesture(surface, .pin(CGPoint(x: 30, y: 40))) // 第二处,序号 2
            #expect(await probe.settles { input.pointed.count == 1 && input.pointed[0].ordinal == 2 })
            input.removePointed(input.pointed[0].id)
            #expect(await probe.settles {
                input.pointed.isEmpty && surface.markers.isEmpty && surface.selections.last?.isEmpty == true
            })
            #expect(dropped.isEmpty) // 撤不单独解钉:到这件事做完一起放
        }
    }

    @Test("草稿装填期的 Esc 让出严格配对:挂上 +1,摘下还回")
    func armEscapeKeysYieldPairs() {
        let before = SessionEscape.yieldCount
        let keys = ArmEscapeKeys()
        keys.install {}
        #expect(SessionEscape.yieldCount == before + 1)
        keys.remove()
        #expect(SessionEscape.yieldCount == before)
        keys.remove() // 再摘一次:不重复还(严格配对、只还一次)
        #expect(SessionEscape.yieldCount == before)
    }

    @Test("有号无块发送:这一批作废(钉当场退、覆盖窗收走),不留到重启")
    func sendCancelsBatchWithoutPointings() async throws {
        let surface = PointingControllerTests.Surface()
        var dropped: [UInt64] = []
        let pointing = fakePointing(surface, drop: { dropped.append($0) })
        try await ChatWindowApprovalProbe.run(pointing: pointing, nextOwner: { 7 }) { probe in
            let input = probe.controller.input
            // 批在选中一件工具时开(领号与开批同一拍):装填着图钉,一处没指就发送
            try await probe.clickWhenReady("指点")
            try await probe.clickWhenReady("图钉, 点一下,知道要指的是哪个控件时用")
            #expect(await probe.settles { input.armedTool == .pin && input.pointingOwner == 7 })
            let view = try #require(probe.inputView)
            probe.window.makeFirstResponder(view)
            view.insertText("就一句话", replacementRange: NSRange(location: NSNotFound, length: 0))
            try await probe.clickWhenReady("发送")
            #expect(await probe.settles { input.pointingOwner == nil && input.armedTool == nil && probe.window.level == .normal })
            #expect(dropped == [7]) // cancelNow:钉当场退、代号作废
            #expect(surface.log.contains("loaded=0") && surface.log.contains("end(7)") && surface.log.contains("endAll"),
                    "\(surface.log.joined())") // 装填卸下、记号清掉、覆盖窗整体收走
        }
    }
}
