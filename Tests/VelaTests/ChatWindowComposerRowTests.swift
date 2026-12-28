import AppKit
import Testing
@testable import Session
@testable import Vela

/// 输入卡片底排(docs/design/chat-window.md「输入卡片」):附件、权限档、模型 · 强度、话筒与发送的组合按钮
@MainActor
@Suite("对话窗口输入卡片底排", .windowTurn, .serialized, .timeLimit(.minutes(3)))
struct ChatWindowComposerRowTests {
    private nonisolated static let widths: [CGFloat] = [360, 440]
    private static let name = "glm-5.3-flash"

    private final class Sent { var texts: [String] = [] }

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
        info.update(model: Self.name, usesZhipu: true)
        let coordinator = SessionCoordinator(dictation: AgentAssemblyTests.HoldingDictation(), agent: AgentAssemblyTests.HoldingDictation())
        final class Holder { var controller: ChatWindowController? }
        let holder = Holder()
        let voice = ChatVoiceInput(transcriber: AgentAssemblyTests.Transcriber("打开日历"), coordinator: coordinator,
                                   onText: { holder.controller?.insertDictation($0) }, onError: { _ in })
        let sent = Sent()
        try await ChatWindowApprovalProbe.run(size: NSSize(width: width, height: 580), voice: voice, modelInfo: info,
                                              onSend: { text, _ in sent.texts.append(text) }) { probe in
            holder.controller = probe.controller
            #expect(await probe.settles { probe.item("语音输入") != nil && probe.item("发送") != nil })
            try await body(Row(probe: probe, voice: voice, info: info, defaults: defaults, sent: sent))
        }
    }

    private func model(in probe: ChatWindowApprovalProbe) -> ChatWindowApprovalProbe.Item? {
        probe.items.first { $0.text.hasPrefix(Self.name) || $0.text == "未选择模型" || $0.text == "other-model" }
    }

    private func permission(in probe: ChatWindowApprovalProbe) -> ChatWindowApprovalProbe.Item? {
        probe.items.first { $0.text.contains("权限") || $0.text.contains("标准") }
    }

    @Test("底排读得到模型与强度;换强度、换模型当场跟着变;不是智谱只写模型名")
    func modelFollowsChanges() async throws {
        try await withRow { row in
            let probe = row.probe
            #expect(await probe.settles { probe.item("glm-5.3-flash · 低") != nil })
            row.defaults.set("max", forKey: ModelPreferences.effortKey)
            #expect(await probe.settles { probe.item("glm-5.3-flash · 最大") != nil })
            row.defaults.set("乱写", forKey: ModelPreferences.effortKey)
            #expect(await probe.settles { probe.item("glm-5.3-flash · 低") != nil })
            row.info.update(model: "other-model", usesZhipu: false)
            #expect(await probe.settles { probe.item("other-model") != nil })
            row.info.update(model: nil, usesZhipu: false)
            #expect(await probe.settles { probe.item("未选择模型") != nil })
        }
    }

    @Test("悬停提示给全名与换法")
    func modelHint() {
        let suite = "vela.tests.composerRow.hint.\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let info = ComposerModelInfo(defaults: UserDefaults(suiteName: suite)!)
        #expect(info.hint == "未选择模型。用 /model 换")
        info.update(model: Self.name, usesZhipu: true)
        #expect(info.hint == "模型 glm-5.3-flash,思考强度低。用 /model、/effort 换")
        info.update(model: "other-model", usesZhipu: false)
        #expect(info.hint == "模型 other-model。用 /model 换")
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

    @Test("默认窗宽下,最长的权限档加最长的强度也写得全,不截断")
    func modelFitsAtDefaultWidth() async throws {
        @MainActor func modelWidth(window: CGFloat) async throws -> CGFloat {
            var found: CGFloat = 0
            try await withRow(width: window) { row in
                let probe = row.probe
                let standard = try #require(permission(in: probe)).frame.width
                probe.permissions.select(.autoApprove)
                row.defaults.set("max", forKey: ModelPreferences.effortKey)
                #expect(await probe.settles {
                    probe.item("glm-5.3-flash · 最大") != nil && (permission(in: probe)?.frame.width ?? 0) > standard
                })
                found = try #require(model(in: probe)).frame.width
            }
            return found
        }
        let wide = try await modelWidth(window: 700)
        #expect(try await modelWidth(window: 440) == wide)
        #expect(try await modelWidth(window: 360) < wide) // 对照:最窄时确实截断了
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
