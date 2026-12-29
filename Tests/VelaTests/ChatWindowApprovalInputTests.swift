import AgentCore
import AppKit
import Testing
import TestWaits
@testable import Session
@testable import Vela

/// 审批卡盖着输入卡片时的键盘、焦点、连点与录音(ADR-0021 第 13 条)
@MainActor
@Suite("对话窗口审批卡的输入", .serialized, .windowTurn, .timeLimit(.minutes(3))) // 逐条跑:理由见 ChatWindowApprovalProbe
struct ChatWindowApprovalInputTests {
    private final class Sent { var texts: [String] = [] }

    /// 输入框有焦点、光标停在 `caret`
    private func focus(_ probe: ChatWindowApprovalProbe, draft: String, caret: Int) async throws -> NSTextView {
        probe.controller.input.draft = draft
        await probe.settles { probe.inputView?.string == draft }
        let input = try #require(probe.inputView)
        #expect(probe.window.makeFirstResponder(input))
        input.setSelectedRange(NSRange(location: caret, length: 0))
        return input
    }

    @Test("盖着时按回车、空格、Tab:不发草稿,也不当成放行;答完焦点与光标回到原处,回车照常发送")
    func keysDoNothingWhileCovered() async throws {
        let sent = Sent()
        try await ChatWindowApprovalProbe.run(onSend: { text, _, _ in sent.texts.append(text) }) { probe in
            let input = try await focus(probe, draft: "周报先别发", caret: 2)
            let task = await probe.ask("t1")
            await probe.settles { probe.item("允许")?.isEnabled == true }
            for key in [ChatWindowApprovalProbe.Key.enter, .keypadEnter, .space, .tab, .enter] { probe.press(key) }
            #expect(sent.texts.isEmpty)
            #expect(probe.approvals.pending.count == 1)
            #expect(probe.controller.input.draft == "周报先别发" && input.string == "周报先别发")
            try await probe.clickWhenReady("允许")
            #expect(await probe.answer(task) == .allowed)
            await probe.settles { probe.window.firstResponder === input }
            #expect(input.selectedRange() == NSRange(location: 2, length: 0))
            probe.press(.enter)
            #expect(sent.texts == ["周报先别发"])
        }
    }

    @Test("审批来的那一拍,界面还没换上审批卡:回车也不发草稿")
    func enterRightAsApprovalArrives() async throws {
        let sent = Sent()
        try await ChatWindowApprovalProbe.run(onSend: { text, _, _ in sent.texts.append(text) }) { probe in
            _ = try await focus(probe, draft: "周报先别发", caret: 0)
            var pressed = false
            probe.approvals.onPending = { _ in
                probe.press(.enter)
                pressed = true
            }
            await probe.ask("t1")
            #expect(pressed)
            #expect(sent.texts.isEmpty)
            #expect(probe.controller.input.draft == "周报先别发")
        }
    }

    @Test("原先没有焦点:答完也不抢焦点")
    func leavesFocusAlone() async throws {
        try await ChatWindowApprovalProbe.run { probe in
            await probe.settles { probe.inputView != nil && probe.window.firstResponder === probe.inputView } // 开窗自己给的那一次
            probe.window.makeFirstResponder(nil)
            await probe.ask("t1")
            await probe.settles { probe.cover != nil }
            try await probe.clickWhenReady("拒绝")
            await probe.settles { probe.cover == nil && probe.inputView?.isEditable == true }
            #expect(probe.window.firstResponder !== probe.inputView)
        }
    }

    @Test("输入法正在组字时来审批:组着的字留在草稿里")
    func keepsComposingText() async throws {
        try await ChatWindowApprovalProbe.run { probe in
            let input = try await focus(probe, draft: "周报", caret: 2)
            // 审批挂出来的那一刻才组上字:测试里没有真的输入法,组着的字过一拍就被系统清掉
            probe.approvals.onPending = { _ in
                input.setMarkedText("xianbie", selectedRange: NSRange(location: 7, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
                #expect(input.hasMarkedText())
            }
            await probe.ask("t1")
            await probe.settles { probe.cover != nil && !input.isSelectable }
            try await probe.clickWhenReady("拒绝")
            await probe.settles { probe.window.firstResponder === input }
            #expect(input.string == "周报xianbie")
            #expect(probe.controller.input.draft == "周报xianbie")
        }
    }

    @Test("换卡瞬间的连点落不到第二件上;过了那一会儿照常能答")
    func rapidSecondClickMissesNextCard() async throws {
        try await ChatWindowApprovalProbe.run { probe in
            let first = await probe.ask("t1")
            let second = await probe.ask("t2")
            await probe.settles { probe.item("允许")?.isEnabled == true }
            let button = try #require(probe.item("允许"))
            probe.click(button)
            probe.refresh()
            #expect(probe.item("t2") != nil && probe.item("允许")?.frame == button.frame) // 第二张上来了,按钮在同一个地方
            for _ in 0..<3 { probe.click(button) }
            #expect(probe.approvals.pending.map(\.taskID) == ["t2"])
            #expect(await probe.answer(first) == .allowed)
            try await probe.clickWhenReady("允许")
            #expect(await probe.answer(second) == .allowed)
        }
    }

    @Test("第一张卡刚出来、最后一张刚收走时的连点:不误放行,也不误发草稿")
    func rapidClicksAroundTheCover() async throws {
        let sent = Sent()
        try await ChatWindowApprovalProbe.run(onSend: { text, _, _ in sent.texts.append(text) }) { probe in
            probe.controller.input.draft = "周报先别发"
            await probe.settles { probe.item("发送")?.isEnabled == true }
            let send = try #require(probe.item("发送"))
            var clicked = false
            probe.approvals.onPending = { _ in
                probe.refresh()
                guard let approve = probe.item("允许"), approve.frame.intersects(send.frame) else { return } // 「允许」正压在「发送」上
                probe.click(approve) // 本来要点「发送」的那一下
                clicked = true
            }
            let task = await probe.ask("t1")
            #expect(clicked && probe.approvals.pending.count == 1)
            await probe.settles { probe.item("允许")?.isEnabled == true }
            probe.click(try #require(probe.item("允许")))
            probe.refresh()
            probe.click(try #require(probe.item("发送"))) // 连点的第二下
            #expect(sent.texts.isEmpty)
            #expect(await probe.answer(task) == .allowed)
            try await probe.clickWhenReady("发送")
            #expect(sent.texts == ["周报先别发"])
        }
    }

    @Test("命令弹窗、权限下拉单开着时来审批:先收起来", arguments: [true, false])
    func closesPopups(command: Bool) async throws {
        try await ChatWindowApprovalProbe.run { probe in
            await probe.settles { probe.controller.composerMenu.openPermissionMenu != nil && probe.inputView != nil }
            let before = ChatWindowFixture.scrollViews(in: probe.window).count
            if command {
                let typed = NSTextView()
                typed.string = "/"
                typed.setSelectedRange(NSRange(location: 1, length: 0))
                probe.controller.composerMenu.textChanged(in: typed)
            } else {
                probe.controller.composerMenu.openPermissionMenu?()
            }
            await probe.settles { ChatWindowFixture.scrollViews(in: probe.window).count == before + 1 }
            await probe.ask("t1")
            await probe.settles { probe.cover != nil && ChatWindowFixture.scrollViews(in: probe.window).count == before }
            try await probe.clickWhenReady("拒绝")
            await probe.settles { probe.cover == nil && ChatWindowFixture.scrollViews(in: probe.window).count == before }
        }
    }

    /// 开一扇窗,语音输入接上:念完识别成「打开日历」,接进草稿
    private func runWithVoice(_ body: @MainActor (ChatWindowApprovalProbe, ChatVoiceInput) async throws -> Void) async throws {
        let coordinator = SessionCoordinator(dictation: AgentAssemblyTests.HoldingDictation(), agent: AgentAssemblyTests.HoldingDictation())
        final class Holder { var controller: ChatWindowController? }
        let holder = Holder()
        let voice = ChatVoiceInput(transcriber: AgentAssemblyTests.Transcriber("打开日历"), coordinator: coordinator,
                                   onText: { holder.controller?.insertDictation($0) }, onError: { _ in })
        try await ChatWindowApprovalProbe.run(voice: voice) { probe in
            holder.controller = probe.controller
            try await body(probe, voice)
        }
    }

    @Test("正在录音时来审批:卡上看得到停止按钮、点一下停下来识别,审批照旧等着;没在录音时卡上没有")
    func recordingStopsFromTheCover() async throws {
        try await runWithVoice { probe, voice in
            await probe.ask("t1")
            await probe.settles { probe.cover != nil }
            #expect(probe.item("停止录音并识别") == nil && probe.item("语音输入") == nil)
            try await probe.clickWhenReady("拒绝")
            await probe.settles { probe.cover == nil }
            voice.toggle()
            #expect(voice.phase == .recording)
            await probe.ask("t2")
            await probe.settles { probe.cover != nil && probe.item("停止录音并识别") != nil }
            let stop = try #require(probe.item("停止录音并识别"))
            #expect(try #require(probe.cover).contains(stop.frame) && stop.frame.width == ChatStyle.controlHeight) // 那粒现在是圆的
            probe.click(stop)
            await probe.settles { probe.controller.input.draft == "打开日历" && voice.phase == .idle }
            #expect(probe.approvals.pending.map(\.taskID) == ["t2"] && probe.cover != nil)
            await probe.settles { probe.item("停止录音并识别") == nil && probe.item("语音输入") == nil }
        }
    }

    @Test("正在录音时来审批:录音不断,识别的字照旧接进草稿,答完焦点回到输入框")
    func recordingGoesOn() async throws {
        try await runWithVoice { probe, voice in
            probe.controller.input.draft = "帮我"
            await probe.settles { probe.inputView?.string == "帮我" }
            voice.toggle()
            #expect(voice.phase == .recording)
            await probe.ask("t1")
            await probe.settles { probe.cover != nil }
            #expect(voice.phase == .recording)
            voice.toggle()
            await probe.settles { probe.inputView?.string == "帮我打开日历" }
            #expect(probe.controller.input.draft == "帮我打开日历")
            #expect(probe.window.firstResponder !== probe.inputView) // 还盖着,不给焦点
            try await probe.clickWhenReady("拒绝")
            await probe.settles { probe.window.firstResponder === probe.inputView }
        }
    }
}
