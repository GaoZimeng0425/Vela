import AgentCore
import AppKit
import HotkeyCenter
import Provider
import ScreenContext
import SwiftUI
import Testing
import TestTempRoot
@testable import Session
@testable import Vela

/// 输入卡片底排(docs/design/chat-window.md「输入卡片」):附件、权限档、模型 · 强度、话筒与发送的组合按钮
@MainActor
@Suite("对话窗口输入卡片底排", .windowTurn, .serialized, .timeLimit(.minutes(5)))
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
        let suite = TestTempRoot.suiteName("composerRow")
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

    @Test("点模型出下拉单:模型平铺、不分供应商,能看图的带「视觉」;底下是思考强度的条;点一行就换、随即收起")
    func pickFromMenu() async throws {
        try await withRow { row in
            let probe = row.probe
            try await probe.clickWhenReady("模型")
            #expect(await probe.settles { probe.item(startingWith: "other-model") != nil })
            let texts = probe.items.map(\.text)
            // 没有供应商的小标题;三个模型按设置页的次序从上到下
            #expect(!texts.contains("智谱") && !texts.contains("别家"), "\(texts)")
            let rows = ["glm-5.3-flash,视觉", "glm-5.3", "other-model,视觉"].map { probe.item($0)?.frame }
            #expect(rows.allSatisfy { $0 != nil }, "\(texts)")
            let tops = rows.compactMap { $0?.minY }
            #expect(tops == tops.sorted(), "\(rows)")
            // 思考强度是一条可调的条,在模型下面;三档不再是三行
            let bar = try #require(effortBar(in: probe), "强度条没找到:\(probe.items.map { "\($0.text)|\($0.frame)" })")
            #expect(bar.frame.minY > (tops.last ?? 0), "\(bar.frame) \(tops)")
            #expect(probe.item("高") == nil && probe.item("最大") == nil, "\(texts)")

            try await probe.clickWhenReady(startingWith: "other-model")
            #expect(await probe.settles { effortBar(in: probe) == nil && probe.item(startingWith: "other-model") == nil })
            #expect(row.sent.models == [ModelRef(provider: "o", model: "other-model")])
        }
    }

    /// 思考强度那条条:读屏念「思考强度,当前的档」。它上面那行字念的只有「思考强度」,条在最下面那一件
    private func effortBar(in probe: ChatWindowApprovalProbe) -> ChatWindowApprovalProbe.Item? {
        probe.items.filter { $0.text.hasPrefix("思考强度") }.max { $0.frame.minY < $1.frame.minY }
    }

    /// 读屏调一次要等它落到读屏树与底排上
    private func adjust(_ row: Row, up: Bool, to level: String) async throws {
        let bar = try #require(effortBar(in: row.probe), "强度条没找到:\(row.probe.items.map { "\($0.text)|\($0.frame)" })")
        #expect(row.probe.adjust(bar, up: up))
        #expect(await row.probe.settles { effortBar(in: row.probe)?.text == "思考强度,\(level)" })
    }

    /// 拖那条条、点单子外面收起都走手势;测试窗口里手势不接合成的点击(2026-12-30 实测,按钮接),这条只测读屏的增减
    @Test("强度的条:读屏调一次换一档、到头不动,单子不收,底排当场跟着变,不碰模型")
    func effortBarAdjusts() async throws {
        try await withRow { row in
            let probe = row.probe
            try await probe.clickWhenReady("模型")
            #expect(await probe.settles { effortBar(in: probe)?.text == "思考强度,低" })
            try await adjust(row, up: true, to: "高")
            #expect(await probe.settles { model(in: probe)?.value == "glm-5.3-flash,思考强度高" })
            #expect(row.defaults.string(forKey: ModelPreferences.effortKey) == "high")
            try await adjust(row, up: true, to: "最大")
            #expect(await probe.settles { model(in: probe)?.value == "glm-5.3-flash,思考强度最大" })
            try await adjust(row, up: true, to: "最大") // 到头:再增不动
            try await adjust(row, up: false, to: "高")
            #expect(await probe.settles { model(in: probe)?.value == "glm-5.3-flash,思考强度高" && effortBar(in: probe) != nil })
            #expect(row.sent.models.isEmpty)
        }
    }

    @Test("搜索框过滤模型:按模型名与供应商名、不分大小写;对不上给一句;收起后再开从头列")
    func searchFiltersModels() async throws {
        try await withRow { row in
            let probe = row.probe
            try await probe.clickWhenReady("模型")
            #expect(await probe.settles { probe.item("搜索模型") != nil })
            row.info.query = " FLASH "
            #expect(await probe.settles { probe.item("glm-5.3") == nil && probe.item(startingWith: "glm-5.3-flash") != nil })
            row.info.query = "别家"
            #expect(await probe.settles { probe.item(startingWith: "other-model") != nil && probe.item(startingWith: "glm-") == nil })
            row.info.query = "zzz"
            #expect(await probe.settles { probe.item("没有对上的模型") != nil })
            row.info.query = ""
            #expect(await probe.settles { probe.item("glm-5.3") != nil && probe.item("没有对上的模型") == nil })
            // 过滤后选一行:单子收起,搜索框清空;下次打开从头列
            row.info.query = "别家"
            #expect(await probe.settles { probe.item(startingWith: "other-model") != nil && probe.item(startingWith: "glm-") == nil })
            try await probe.clickWhenReady(startingWith: "other-model")
            #expect(await probe.settles { effortBar(in: probe) == nil && row.info.query == "" })
            try await probe.clickWhenReady("模型")
            #expect(await probe.settles { probe.item("glm-5.3") != nil && probe.item(startingWith: "glm-5.3-flash") != nil && row.info.query == "" })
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
            #expect(probe.item(startingWith: "思考强度") == nil)
        }
    }

    @Test("悬停提示写全:模型、强度、怎么换")
    func modelHint() {
        let suite = TestTempRoot.suiteName("composerRow.hint")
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

    @Test("一键进入指点:窗口收起、批开(胶囊那路,工具键不上)、没有下拉;关闭或窗口叫回来都收胶囊,指向块与草稿留着")
    func pointingEntry() async throws {
        let surface = PointingControllerTests.Surface()
        var dropped: [UInt64] = []
        let pointing = fakePointing(surface, drop: { dropped.append($0) })
        try await ChatWindowApprovalProbe.run(pointing: pointing, nextOwner: { 7 }) { probe in
            let controller = probe.controller
            let input = controller.input
            await probe.settles { probe.item("指点") != nil }
            #expect(input.pointingOwner == nil) // 号在第一次进入指点时领,不是开窗时
            // 一键进入:窗口收起,胶囊(对话窗口那路)浮出;下拉没有了
            try await probe.clickWhenReady("指点")
            #expect(await probe.settles {
                !probe.window.isVisible && controller.isPointingCapsuleOpen && input.pointingOwner == 7
            })
            #expect(surface.log.contains("begin(7,toolbar=on,keys=off)"), "\(surface.log.joined())") // 工具键不上
            #expect(surface.log.contains("toolbar.on"))
            // 关胶囊(关闭钮同一路):卸装填、胶囊收起、窗口原位原样回来;批与指向块(还没指就只有号)留着
            let yieldBefore = SessionEscape.yieldCount // 一键进入不再让出会话期 Esc(本地监视器删了)
            controller.closePointingCapsule()
            #expect(await probe.settles {
                probe.window.isVisible && !controller.isPointingCapsuleOpen && input.pointingOwner == 7
                    && surface.log.contains("toolbar.off")
            })
            #expect(input.armedTool == nil) // 装填卸了
            #expect(dropped.isEmpty) // 关胶囊不放钉:批还开着,钉到这件事做完才放
            #expect(SessionEscape.yieldCount == yieldBefore) // 让出计数无残留
            // 再点「指点」:进到同一批(同号幂等),不重开批账
            try await probe.clickWhenReady("指点")
            #expect(await probe.settles { !probe.window.isVisible && controller.isPointingCapsuleOpen })
            #expect(surface.log.filter { $0.hasPrefix("begin(") } == ["begin(7,toolbar=on,keys=off)"])
            // 窗口被别的方式叫回来(热键的 show):胶囊自动关,窗口照常出现
            controller.show()
            #expect(await probe.settles { probe.window.isVisible && !controller.isPointingCapsuleOpen })
            #expect(input.armedTool == nil)
            // 审批卡盖住输入卡片:按钮随卡片一起隐去
            _ = await probe.ask("t-point")
            #expect(await probe.settles { probe.item("指点") == nil })
        }
    }

    @Test("「重新开始对话」作废草稿批:放钉、清块、号置空;胶囊与装填先关掉也一样")
    func startOverCancelsDraftBatch() async throws {
        let surface = PointingControllerTests.Surface()
        var dropped: [UInt64] = []
        let pointing = fakePointing(surface, drop: { dropped.append($0) })
        try await ChatWindowApprovalProbe.run(pointing: pointing, nextOwner: { 7 }) { probe in
            let controller = probe.controller
            controller.pin.toggle()
            #expect(await probe.settles { probe.window.level == ChatWindowController.pinnedLevel })
            // 进入指点,在胶囊上挑圈选,补一块指向
            try await probe.clickWhenReady("指点")
            surface.onToolbarTap?(.lasso) // 胶囊上的工具按钮走工具栏同一路
            #expect(await probe.settles { controller.input.armedTool == .lasso })
            controller.input.addPointed(PointingInput(tool: .pin, point: .zero,
                                                      target: PointedElement(ref: "e1", role: "AXButton", label: "删除", appName: "备忘录")),
                                        ordinal: 1)
            // 「重新开始对话」两条路(菜单与 /new)汇到 AppEnvironment.startOverAgent,开头作废草稿批(接线见该函数)
            await controller.discardDraftPointing()
            #expect(await probe.settles {
                controller.input.pointed.isEmpty && controller.input.pointingOwner == nil && controller.input.armedTool == nil
                    && !controller.isPointingCapsuleOpen && probe.window.isVisible // 胶囊与「为胶囊收窗」一起结束,窗口跟着回来
            })
            #expect(dropped == [7]) // cancel 按归属当场放钉
        }
    }

    /// 手势做一笔(假 resolve 立即落定):图钉认出元素,截图带范围与那张图
    private func gesture(_ surface: PointingControllerTests.Surface, _ gesture: PointingGesture) {
        surface.onGestureBegan?() // 先记「正在做」,手势才被收
        surface.onGesture?(gesture)
    }

    /// 一键进入后在胶囊上挑工具(测试侧直接点工具栏那一路)
    private func armOnCapsule(_ surface: PointingControllerTests.Surface, _ tool: PointingTool) {
        surface.onToolbarTap?(tool)
    }

    @Test("装填中发送:关胶囊回来再发,装填卸下、覆盖窗收走、记号清掉;这一批按交出收(图随消息当附件,不进单格槽)")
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
            let yieldAtArm = SessionEscape.yieldCount
            // 进入指点,胶囊上装图钉,指一处
            try await probe.clickWhenReady("指点")
            #expect(await probe.settles { !probe.window.isVisible })
            armOnCapsule(surface, .pin)
            #expect(await probe.settles { input.armedTool == .pin })
            gesture(surface, .pin(CGPoint(x: 15, y: 25)))
            #expect(await probe.settles { input.pointed.count == 1 && probe.item("第 1 处指向:button「删除」") != nil })
            // 换截图装填(胶囊上再点一件;可连用、不自动卸),截一张带图的:交出后单格槽该是空的(图已随消息当附件)
            armOnCapsule(surface, .screenshot)
            #expect(await probe.settles { input.armedTool == .screenshot })
            gesture(surface, .screenshot(CGRect(x: 0, y: 0, width: 30, height: 40)))
            #expect(await probe.settles { input.pointed.count == 2 })
            // 关胶囊回窗口,草稿打字,发送
            probe.controller.closePointingCapsule()
            #expect(await probe.settles { probe.window.isVisible && probe.item("发送") != nil })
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
            #expect(shots.take() == nil) // 打字那路不再进单格槽:图随消息当附件发出(ADR-0049 第三轮真机反馈)
            #expect(dropped.isEmpty) // 换装填不重开批账:图钉那处的钉跟着批移交,归 PointingPins 持有(handoverBeforeSend 盯)
            #expect(SessionEscape.yieldCount == yieldAtArm) // 让出计数无残留
        }
    }

    @Test("同一批里换工具:图钉钉一处,胶囊换截图再框一块,发送时两处都在、先前钉的不退、覆盖窗收走")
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
            // 进入指点,胶囊上装图钉,钉一处认得出的元素
            try await probe.clickWhenReady("指点")
            #expect(await probe.settles { !probe.window.isVisible && input.pointingOwner == 7 })
            armOnCapsule(surface, .pin)
            #expect(await probe.settles { input.armedTool == .pin })
            gesture(surface, .pin(CGPoint(x: 15, y: 25)))
            #expect(await probe.settles { input.pointed.count == 1 && probe.item("第 1 处指向:button「删除」") != nil })
            #expect(begun == [7]) // 第一处要查元素的指点之前登记代号
            // 胶囊上换截图:同一批,不重开批账(换工具不再 begin)
            armOnCapsule(surface, .screenshot)
            #expect(await probe.settles { input.armedTool == .screenshot })
            #expect(surface.log.filter { $0.hasPrefix("begin(") } == ["begin(7,toolbar=on,keys=off)"])
            gesture(surface, .screenshot(CGRect(x: 0, y: 0, width: 30, height: 40)))
            #expect(await probe.settles { input.pointed.count == 2 && probe.item("第 2 处指向:截图 30×40") != nil })
            // 关胶囊回窗口,发送:正文「用户指了」两处、图钉那处在前;先前钉的没在发送这一刻被退掉
            probe.controller.closePointingCapsule()
            #expect(await probe.settles { probe.window.isVisible })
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

    @Test("单独取消在指向块上:块多一块 x 掉,控制器账与屏上记号同走;钉不单独解")
    func selectionRemovalSyncsBothWays() async throws {
        let surface = PointingControllerTests.Surface()
        var dropped: [UInt64] = []
        let pointing = fakePointing(surface, drop: { dropped.append($0) })
        try await ChatWindowApprovalProbe.run(pointing: pointing, nextOwner: { 7 }) { probe in
            let input = probe.controller.input
            // 进入指点,图钉钉一处:块上草稿、号 7、序号 1(屏上记号的那个数)
            try await probe.clickWhenReady("指点")
            #expect(await probe.settles { !probe.window.isVisible })
            armOnCapsule(surface, .pin)
            #expect(await probe.settles { input.armedTool == .pin })
            gesture(surface, .pin(CGPoint(x: 15, y: 25)))
            #expect(await probe.settles { input.pointed.count == 1 && input.pointed[0].ordinal == 1 })
            #expect(surface.markers.count == 2) // 没认出的先上屏,认出后换上有目标的
            // 关胶囊回窗口,点块的 x:控制器同一拍撤掉那一处,屏上记号跟着清
            probe.controller.closePointingCapsule()
            #expect(await probe.settles { probe.window.isVisible && probe.item("第 1 处指向:button「删除」") != nil })
            input.removePointed(input.pointed[0].id)
            #expect(await probe.settles { input.pointed.isEmpty && probe.item("第 1 处指向") == nil })
            #expect(surface.markers.isEmpty)
            #expect(dropped.isEmpty) // 撤不单独解钉:到这件事做完一起放
        }
    }

    @Test("Esc 那一路:胶囊开着按一下 = 关胶囊回窗口(批与指向块留着);没开时不算接管,窗口与批不动")
    func escapeClosesCapsule() async throws {
        let surface = PointingControllerTests.Surface()
        var dropped: [UInt64] = []
        let pointing = fakePointing(surface, drop: { dropped.append($0) })
        try await ChatWindowApprovalProbe.run(pointing: pointing, nextOwner: { 7 }) { probe in
            let controller = probe.controller
            let input = controller.input
            // 没开时:不算接管,窗口与批都不动
            #expect(!controller.escapePressed())
            #expect(probe.window.isVisible && input.pointingOwner == nil)
            // 进入指点,装图钉,指一处;Esc 一下 = 关胶囊回窗口,批与指向块留着
            try await probe.clickWhenReady("指点")
            #expect(await probe.settles { !probe.window.isVisible && controller.isPointingCapsuleOpen })
            armOnCapsule(surface, .pin)
            #expect(await probe.settles { input.armedTool == .pin })
            gesture(surface, .pin(CGPoint(x: 15, y: 25)))
            #expect(await probe.settles { input.pointed.count == 1 })
            #expect(controller.escapePressed())
            #expect(await probe.settles {
                probe.window.isVisible && !controller.isPointingCapsuleOpen
                    && input.armedTool == nil && input.pointed.count == 1 && input.pointingOwner == 7
            })
            #expect(dropped.isEmpty) // 关胶囊不放钉:批还开着,钉到这件事做完才放
        }
    }

    @Test("两批交错:按住说话开批接走胶囊(标志清、它的装填与小条不碰、窗口仍藏着);叫回窗口也不收它的小条")
    func voiceTakeoverClosesCapsule() async throws {
        let surface = PointingControllerTests.Surface()
        var dropped: [UInt64] = []
        let pointing = fakePointing(surface, drop: { dropped.append($0) })
        try await ChatWindowApprovalProbe.run(pointing: pointing, nextOwner: { 7 }) { probe in
            let controller = probe.controller
            let input = controller.input
            try await probe.clickWhenReady("指点")
            #expect(await probe.settles { !probe.window.isVisible && controller.isPointingCapsuleOpen })
            armOnCapsule(surface, .lasso)
            #expect(await probe.settles { input.armedTool == .lasso })
            // 按住说话开批(owner 8):接走装填态与小条;胶囊标志清、草稿的装填记录清,窗口仍藏着,
            // 按住说话的小条不收(日志里没有 toolbar.off)
            await pointing.beginNow(.init(owner: 8, showsToolbar: true, enablesToolKeys: true))
            #expect(await probe.settles {
                !controller.isPointingCapsuleOpen && input.armedTool == nil && !probe.window.isVisible
            })
            #expect(!surface.log.contains("toolbar.off"), "\(surface.log.joined())")
            // 叫回窗口:胶囊本来已结束,不会再碰按住说话的小条
            controller.show()
            #expect(await probe.settles { probe.window.isVisible && input.pointingOwner == 7 })
            #expect(!surface.log.contains("toolbar.off"), "\(surface.log.joined())")
            #expect(dropped.isEmpty)
        }
    }

    @Test("有号无块发送:这一批作废(钉当场退、覆盖窗收走),不留到重启")
    func sendCancelsBatchWithoutPointings() async throws {
        let surface = PointingControllerTests.Surface()
        var dropped: [UInt64] = []
        let pointing = fakePointing(surface, drop: { dropped.append($0) })
        try await ChatWindowApprovalProbe.run(pointing: pointing, nextOwner: { 7 }) { probe in
            let input = probe.controller.input
            // 批在一键进入时开(领号与开批同一拍):胶囊上装了图钉,一处没指就关胶囊、发送
            try await probe.clickWhenReady("指点")
            #expect(await probe.settles { input.pointingOwner == 7 && !probe.window.isVisible })
            armOnCapsule(surface, .pin)
            #expect(await probe.settles { input.armedTool == .pin })
            probe.controller.closePointingCapsule()
            #expect(await probe.settles { probe.window.isVisible })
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

    @Test("屏上记号的 x:控制器撤这一处,对话窗口里对应的指向块跟着没了(ADR-0049 第三轮真机反馈)")
    func markerRemoveDropsDraftChip() async throws {
        let surface = PointingControllerTests.Surface()
        let pointing = fakePointing(surface)
        try await ChatWindowApprovalProbe.run(pointing: pointing, nextOwner: { 7 }) { probe in
            let input = probe.controller.input
            try await probe.clickWhenReady("指点")
            #expect(await probe.settles { !probe.window.isVisible })
            armOnCapsule(surface, .pin)
            gesture(surface, .pin(CGPoint(x: 15, y: 25)))
            #expect(await probe.settles { input.pointed.count == 1 && input.pointed[0].ordinal == 1 })
            // 屏上记号的 x(覆盖窗报来,带归属与序号):控制器账与记号清,指向块同走
            surface.onMarkerRemove?(7, 1)
            #expect(await probe.settles { input.pointed.isEmpty && probe.item("第 1 处指向") == nil })
            #expect(surface.markers.isEmpty && surface.log.contains("remove(1)"))
        }
    }
}
