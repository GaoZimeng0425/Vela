import AgentCore
import AppKit
import Provider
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
                                              onSend: { text, _ in sent.texts.append(text) }) { probe in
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
        (756, PermissionMode.autoApprove, "max", Fit.full),
        (440, .standard, "low", .full),
        (440, .standard, "max", .noEffort),
        (440, .autoApprove, "low", .noEffort),
        (360, .standard, "low", .modelIcon),
        (360, .autoApprove, "low", .icons),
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
            for (width, fit) in [(CGFloat(360), Fit.modelIcon), (700, .full)] {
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
}
