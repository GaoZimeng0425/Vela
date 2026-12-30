import AppKit
import StatusSurface
import Testing
@testable import Vela

/// 输入框超过 6 行时的渐隐:正在打字的那一行与输入法组着的字不能落在渐隐里
@MainActor
@Suite("输入框的渐隐", .timeLimit(.minutes(5)))
struct ScrollFadeInputTests {
    private struct Field {
        let scroll: NSScrollView
        let text: NSTextView
        let fade: ClipViewFade

        /// 光标放到第 `line` 行末(从 0 数),那一行滚到看得见
        @MainActor func caret(atLine line: Int) {
            let lines = text.string.components(separatedBy: "\n")
            let location = lines.prefix(line + 1).joined(separator: "\n").utf16.count
            text.setSelectedRange(NSRange(location: location, length: 0))
            text.scrollRangeToVisible(text.selectedRange())
            fade.refresh()
        }

        @MainActor var typing: NSRect { ChatInputField.typingRect(in: text)! }

        /// 打字的那一行整个在两段渐隐之间
        @MainActor var typingIsClear: Bool {
            let visible = scroll.contentView.bounds
            return typing.minY >= visible.minY + fade.amounts.top - 0.5 && typing.maxY <= visible.maxY - fade.amounts.bottom + 0.5
        }
    }

    private func field(lines: Int) throws -> Field {
        _ = NSApplication.shared
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 300, height: 110)
        let text = try #require(scroll.documentView as? NSTextView)
        text.font = ChatInputField.font
        text.textContainerInset = NSSize(width: 0, height: 4)
        text.string = (0..<lines).map { "第 \($0) 行" }.joined(separator: "\n")
        let layout = try #require(text.layoutManager)
        layout.ensureLayout(for: try #require(text.textContainer))
        text.sizeToFit()
        scroll.layoutSubtreeIfNeeded()
        return Field(scroll: scroll, text: text, fade: ClipViewFade(scroll) { [weak text] in text.flatMap(ChatInputField.typingRect) })
    }

    @Test("放得下:不渐隐")
    func fits() throws {
        let field = try field(lines: 3)
        field.caret(atLine: 2)
        #expect(field.fade.amounts == ScrollFadeAmounts())
        #expect(field.scroll.contentView.layer?.mask == nil)
    }

    @Test("在末尾打字:上边渐隐,打字的那一行读得清")
    func typingAtEnd() throws {
        let field = try field(lines: 20)
        field.caret(atLine: 19)
        #expect(field.fade.amounts.top == ScrollFade.length)
        #expect(field.typingIsClear)
    }

    @Test("光标行停在上下任一边:那一边的渐隐让开它,滚开后渐隐回来")
    func caretAtEdges() throws {
        let field = try field(lines: 20)
        for line in [19, 3, 4, 15, 0] {
            field.caret(atLine: line)
            #expect(field.typingIsClear, "第 \(line) 行:\(field.fade.amounts)")
        }
    }

    @Test("光标行滚出眼前:两边照常渐隐,不因为它在上面或下面就变回硬切", arguments: [0, 19])
    func caretOutOfSight(line: Int) throws {
        let field = try field(lines: 20)
        field.caret(atLine: line)
        field.scroll.contentView.scroll(to: NSPoint(x: 0, y: 100))
        #expect(field.fade.amounts == ScrollFadeAmounts(top: ScrollFade.length, bottom: ScrollFade.length))
        #expect(field.scroll.contentView.layer?.mask != nil)
    }

    @Test("输入法组着的字整段不在渐隐里")
    func markedTextIsClear() throws {
        let field = try field(lines: 20)
        field.caret(atLine: 19)
        field.text.setMarkedText("zhengzai", selectedRange: NSRange(location: 8, length: 0),
                                 replacementRange: NSRange(location: NSNotFound, length: 0))
        field.text.scrollRangeToVisible(field.text.markedRange())
        field.fade.refresh()
        #expect(field.typingIsClear, "\(field.fade.amounts)")
    }

    @Test("选中一段文字不算在打字:照常渐隐")
    func selectionDoesNotHold() throws {
        let field = try field(lines: 20)
        field.text.setSelectedRange(NSRange(location: 0, length: field.text.string.utf16.count))
        #expect(ChatInputField.typingRect(in: field.text) == nil)
    }
}
