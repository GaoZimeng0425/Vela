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

    @Test("拼音长到一行放不下:输入框当场长高,不等上屏")
    func growsWhileComposing() async throws {
        try await withInput { probe, input in
            let before = input.enclosingScrollView?.frame.height ?? 0
            compose(String(repeating: "zhongwen ", count: 14), in: input)
            #expect(await probe.settles { (input.enclosingScrollView?.frame.height ?? 0) > before + 8 })
        }
    }
}
