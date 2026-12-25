import AppKit
import Testing
import TestWaits
@testable import Vela

/// 输入框的占位字「给 Vela 留言…」:输入法还在组字时,屏上已经有字了,草稿却还是空的——占位照样要让开
@MainActor
@Suite("输入框的占位字", .serialized, .windowTurn, .timeLimit(.minutes(3)))
struct ChatInputPlaceholderTests {
    private static let placeholder = "给 Vela 留言…"
    private static let anywhere = NSRange(location: NSNotFound, length: 0)

    /// 输入法组字的一步:`text` 是此刻带下划线的那一段,空的就是把它删光了
    private func compose(_ text: String, in input: NSTextView) {
        input.setMarkedText(text, selectedRange: NSRange(location: (text as NSString).length, length: 0), replacementRange: Self.anywhere)
    }

    private func withInput(_ body: @MainActor (ChatWindowApprovalProbe, NSTextView) async throws -> Void) async throws {
        try await ChatWindowApprovalProbe.run { probe in
            await probe.settles { probe.inputView != nil && probe.item(Self.placeholder) != nil }
            let input = try #require(probe.inputView)
            #expect(probe.item(Self.placeholder) != nil, "空着时该有占位字")
            probe.window.makeFirstResponder(input)
            // 刚拿到焦点那一会儿,系统会把组着的字收掉(测试里没有真的输入法):等它过去再组字
            try await Task.sleep(for: .milliseconds(400))
            try await body(probe, input)
        }
    }

    @Test("拼音还没上屏:占位字让开;上屏后不回来,删光了才回来")
    func hidesWhileComposing() async throws {
        try await withInput { probe, input in
            compose("n", in: input)
            #expect(input.hasMarkedText(), "量高度把正在组的字弄丢了")
            #expect(await probe.settles { probe.item(Self.placeholder) == nil }, "组字时占位字还压在拼音上")
            #expect(input.hasMarkedText() && input.string == "n", "占位字让开之后,组着的字还要在")
            compose("ni hao", in: input)
            #expect(await probe.settles { probe.item(Self.placeholder) == nil })
            #expect(probe.controller.input.draft.isEmpty, "没上屏的拼音不算草稿")

            input.insertText("你好", replacementRange: Self.anywhere)
            #expect(await probe.settles { probe.controller.input.draft == "你好" })
            #expect(probe.item(Self.placeholder) == nil)

            input.selectAll(nil)
            input.deleteBackward(nil)
            #expect(await probe.settles { probe.item(Self.placeholder) != nil }, "删光了占位字该回来")
        }
    }

    @Test("拼音打到一半全删掉:占位字回来")
    func returnsWhenCompositionIsCancelled() async throws {
        try await withInput { probe, input in
            compose("n", in: input)
            #expect(await probe.settles { probe.item(Self.placeholder) == nil })
            compose("", in: input)
            #expect(await probe.settles { probe.item(Self.placeholder) != nil })
            #expect(probe.controller.input.draft.isEmpty && input.string.isEmpty)
        }
    }

    @Test("拼音打到一半就地收下(切走焦点那一类):字留在草稿里,不被擦掉")
    func keepsUnmarkedText() async throws {
        try await withInput { probe, input in
            compose("nihao", in: input)
            #expect(await probe.settles { probe.item(Self.placeholder) == nil })
            input.unmarkText()
            #expect(await probe.settles { probe.controller.input.draft == "nihao" })
            #expect(input.string == "nihao" && probe.item(Self.placeholder) == nil)
        }
    }

    /// 组字结束了、系统却没说一声:回调摘掉再收下
    private func endQuietly(_ input: NSTextView) throws {
        let field = try #require(input as? ComposingTextView)
        let report = field.onComposing
        field.onComposing = nil
        field.unmarkText()
        field.onComposing = report
    }

    @Test("组字悄悄结束:下一次刷新把字收进草稿,不照空草稿擦掉")
    func keepsQuietlyEndedText() async throws {
        try await withInput { probe, input in
            compose("nihao", in: input)
            #expect(await probe.settles { probe.item(Self.placeholder) == nil })
            try endQuietly(input)
            probe.controller.input.focusToken += 1 // 随便哪样变了,界面都会刷新
            #expect(await probe.settles { probe.controller.input.draft == "nihao" })
            #expect(input.string == "nihao")
        }
    }

    @Test("组字中草稿被别处改了(发送后清空、语音接了字):以改过的为准,旧字不回来", arguments: ["", "周报 语音接的"], [false, true])
    func programmaticChangeWins(_ changed: String, commits: Bool) async throws {
        try await withInput { probe, input in
            input.insertText("周报", replacementRange: Self.anywhere)
            #expect(await probe.settles { probe.controller.input.draft == "周报" })
            compose("ni", in: input)
            probe.controller.input.draft = changed
            if commits { input.insertText("你", replacementRange: Self.anywhere) } else { input.unmarkText() }
            #expect(await probe.settles { input.string == changed })
            #expect(probe.controller.input.draft == changed)
        }
    }

    @Test("组字中把话发出去,紧接着审批卡盖上来:发出去的字不回草稿;揭开后打的字照常进草稿")
    func coverAfterSendKeepsDraftEmpty() async throws {
        try await withInput { probe, input in
            input.insertText("周报", replacementRange: Self.anywhere)
            #expect(await probe.settles { probe.controller.input.draft == "周报" })
            probe.approvals.onPending = { _ in
                compose("ni", in: input)
                probe.controller.input.draft = "" // 等同发送
            }
            await probe.ask("t1")
            #expect(await probe.settles { probe.cover != nil && !input.isSelectable && input.string.isEmpty })
            #expect(probe.controller.input.draft.isEmpty)
            try await probe.clickWhenReady("拒绝")
            #expect(await probe.settles { probe.cover == nil && input.isEditable })
            input.insertText("好", replacementRange: Self.anywhere)
            #expect(await probe.settles { probe.controller.input.draft == "好" })
        }
    }

    @Test("组字悄悄结束后语音写进字、又发出去:清空了就是空的,占位字回来")
    func staysEmptyAfterSend() async throws {
        try await withInput { probe, input in
            compose("ni", in: input)
            #expect(await probe.settles { probe.item(Self.placeholder) == nil })
            try endQuietly(input)
            probe.controller.input.draft = "语音写的"
            #expect(await probe.settles { input.string == "语音写的" })
            probe.controller.input.draft = ""
            #expect(await probe.settles { input.string.isEmpty && probe.item(Self.placeholder) != nil })
            try await Task.sleep(for: .milliseconds(200)) // 收尾排在下一拍,过了它草稿还得是空的
            #expect(probe.controller.input.draft.isEmpty && input.string.isEmpty)
        }
    }

    @Test("拼音长到一行放不下:输入框当场长高,不等上屏")
    func growsWhileComposing() async throws {
        try await withInput { probe, input in
            let before = input.enclosingScrollView?.frame.height ?? 0
            compose(String(repeating: "zhongwen ", count: 14), in: input)
            #expect(await probe.settles { (input.enclosingScrollView?.frame.height ?? 0) > before + 8 })
        }
    }
}
