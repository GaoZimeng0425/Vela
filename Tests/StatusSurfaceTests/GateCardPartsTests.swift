import AppKit
import SwiftUI
import Testing
@testable import StatusSurface

/// 放行卡的零件(浮窗的放行卡、对话窗口的审批卡、任务面板的放行条共用):理由的拆法、按钮的文案与高度、第三个按钮出不出现。
/// 真 SwiftUI 布局一遍量尺寸,不比具体像素(字体与系统版本会变),只比「是不是整点」「谁比谁大」
@MainActor
@Suite("放行卡零件", .timeLimit(.minutes(1)))
struct GateCardPartsTests {
    private func size<V: View>(_ view: V) -> CGSize {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.environment(\.colorScheme, .dark))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize
    }

    @Test("理由拆成问的话与命令:只有跑脚本的放行带命令")
    func reasonSplitsIntoQuestionAndCommand() {
        let script = GateReason("执行命令?\ngit status -s")
        #expect(script.question == "执行命令?")
        #expect(script.command == "git status -s")

        let sentence = "退出「终端」?有未保存内容时应用会自己提示保存"
        #expect(GateReason(sentence).question == sentence)
        #expect(GateReason(sentence).command == nil)
    }

    @Test("命令里的换行原样保留;问话后面没有命令时不给空块")
    func reasonKeepsLineBreaksAndDropsEmptyCommand() {
        #expect(GateReason("执行命令?\ncd a\nls").command == "cd a\nls")
        #expect(GateReason("执行命令?\n").command == nil)
        #expect(GateReason("执行命令?").command == nil)
        #expect(GateReason("").command == nil)
        #expect(GateReason("").question == "")

        // 没有命令时与「只有一句问话」一样高:没多画出一个空块
        let withBlock = size(GateReasonText(GateReason("执行命令?\nls"), size: .compact)).height
        let sentenceOnly = size(GateReasonText(GateReason("执行命令?\n"), size: .compact)).height
        #expect(withBlock > sentenceOnly + 20)
    }

    @Test("四个按钮的文案与次序:浮窗与对话窗口同一套")
    func buttonTitles() {
        #expect(GateButton.Role.deny.title == "拒绝")
        #expect(GateButton.Role.alwaysAllow.title == "始终允许")
        #expect(GateButton.Role.conversation.title == "本次一直同意")
        #expect(GateButton.Role.approve.title == "放行")
        #expect(GateButton.Role.allCases == [.deny, .alwaysAllow, .conversation, .approve])
    }

    @Test("按钮高度是整点:浮窗按内容的理想尺寸建窗、尺寸取整;对话窗口里的小一号更矮")
    func buttonHeightsAreWholePoints() {
        for role in GateButton.Role.allCases {
            let regular = size(GateButton(role: role) {}).height
            let compact = size(GateButton(role: role, size: .compact) {}).height
            #expect(regular == regular.rounded(), "常规号 \(role.title): \(regular)")
            #expect(compact == compact.rounded(), "小一号 \(role.title): \(compact)")
            #expect(compact < regular, "\(role.title)")
        }
    }

    @Test("一排按钮:说得清范围的规则才出「始终允许」,那一排更宽")
    func rowGrowsWithAlwaysAllow() {
        func width(alwaysAllow: (() -> Void)?) -> CGFloat {
            size(GateButtons(size: .compact, shortcuts: false, deny: {}, alwaysAllow: alwaysAllow, conversation: nil, approve: {})).width
        }
        let two = width(alwaysAllow: nil)
        let three = width(alwaysAllow: {})
        #expect(two > 40)
        #expect(three > two + 60)
    }

    private func row(_ size: GateCardSize, always: Bool = true, conversation: Bool = true, approve: Bool = true) -> GateButtons {
        GateButtons(size: size, shortcuts: false, deny: {}, alwaysAllow: always ? {} : nil,
                    conversation: conversation ? {} : nil, approve: approve ? {} : nil)
    }

    @Test("四个按钮:放得下排一行,放不下排两行;每个按钮保持原宽,不截字", arguments: [GateCardSize.regular, .compact])
    func fourButtonsWrapInsteadOfTruncating(size: GateCardSize) {
        let oneLine = self.size(GateButton(role: .deny, size: size) {}).height
        let wide = self.size(row(size).frame(width: 460))
        #expect(wide.height == oneLine)
        let narrow = self.size(row(size).frame(width: 260))
        #expect(narrow.height > oneLine * 2)
        // 两行里最宽的一行放得进 260:按钮没被压窄
        let pair = self.size(row(size, always: false).fixedSize()).width
        #expect(pair - self.size(GateButton(role: .deny, size: size) {}).width <= 260)
        #expect(self.size(row(size).fixedSize()).width > 260)
    }

    @Test("可以不给的两项:nil 就不出")
    func optionalChoicesAreOmitted() {
        func width(_ view: GateButtons) -> CGFloat { size(view.fixedSize()).width }
        let all = width(row(.compact))
        #expect(width(row(.compact, conversation: false)) < all - 60)
        #expect(width(row(.compact, approve: false)) < all - 30)
    }

    @Test("范围说明:两种各占一行,都没有就什么都不画")
    func scopeLines() {
        func height(_ conversation: String?, _ always: String?) -> CGFloat {
            size(VStack(spacing: 0) { GateScopeText(conversation: conversation, always: always) }.frame(width: 360)).height
        }
        let one = height("普通命令", nil)
        #expect(one > 0)
        #expect(height(nil, "命令头「ls」") == one)
        #expect(height("普通命令", "命令头「ls」") > one * 1.8)
        #expect(height(nil, nil) == 0)
    }

    @Test("命令块跟着命令变长:长命令折行后比短命令高")
    func commandBlockGrowsWithCommand() {
        let short = size(GateReasonText(GateReason("执行命令?\nls"), size: .compact).frame(width: 364)).height
        let long = size(GateReasonText(
            GateReason("执行命令?\n" + String(repeating: "find ~/Downloads -type f ", count: 10)), size: .compact
        ).frame(width: 364)).height
        #expect(long > short + 40)
    }

    // MARK: - 命令块封顶,长的在块里滚(命令上限 2000 字、40 行)

    private func lines(_ count: Int) -> String {
        (1...count).map { "echo 第 \($0) 行" }.joined(separator: "\n")
    }

    /// 视图里的滚动区(没有就是 nil)
    private func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.lazy.compactMap { self.scrollView(in: $0) }.first
    }

    /// 放进一扇不显示的窗口里布局:不在窗口里时滚动区的内容还没摆开,量不出全文多高。窗口要拿着,放掉就量不到了
    private func windowed<V: View>(_ view: V) -> (host: NSHostingView<V>, window: NSWindow) {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return (host, window)
    }

    /// 与命令块一样排的一段字,不套滚动:量全文该有多高
    private func plainHeight(_ command: String, _ size: GateCardSize) -> CGFloat {
        self.size(Text(command).font(DesignTokens.Typography.mono).lineSpacing(size.commandLineSpacing)
            .padding(size.blockInset).frame(maxWidth: .infinity, alignment: .leading).frame(width: 364)).height
    }

    @Test("短命令:块多高全看命令,不套滚动", arguments: [GateCardSize.regular, .compact])
    func shortCommandKeepsItsHeight(size: GateCardSize) {
        for count in [1, 2, 12] {
            let question = self.size(GateReasonText(GateReason("执行命令?"), size: size).frame(width: 364)).height
            let view = GateReasonText(GateReason("执行命令?\n" + lines(count)), size: size).frame(width: 364)
            #expect(self.size(view).height == question + size.rowSpacing + plainHeight(lines(count), size), "\(count) 行")
            let (host, window) = windowed(view)
            withExtendedLifetime(window) { #expect(scrollView(in: host) == nil, "\(count) 行") }
        }
    }

    @Test("40 行的命令:块封顶、全文在块里滚得到,三个按钮都在卡内", arguments: [GateCardSize.regular, .compact])
    func longCommandScrollsInsideBlock(size: GateCardSize) throws {
        final class Frames { var buttons = CGRect.zero }
        let frames = Frames()
        func card(_ command: String) -> some View {
            VStack(alignment: .leading, spacing: size.rowSpacing) {
                GateReasonText(GateReason("执行命令?\n" + command), size: size)
                GateScopeText(conversation: nil, always: "命令头「echo」")
                GateButtons(size: size, shortcuts: false, deny: {}, alwaysAllow: {}, conversation: nil, approve: {})
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("card")) } action: { frames.buttons = $0 }
            }
            .frame(width: 364)
            .coordinateSpace(.named("card"))
        }
        let row = self.size(GateButtons(size: size, shortcuts: false, deny: {}, alwaysAllow: {}, conversation: nil, approve: {}))

        let (host, window) = windowed(card(lines(40)))
        defer { window.close() }
        // 再长也不再长高:40 行与 20 行的卡一样高,比全文矮得多
        #expect(host.fittingSize.height == self.size(card(lines(20))).height)
        #expect(host.fittingSize.height < plainHeight(lines(40), size) - 200)
        // 按钮那一排整排在卡内,没被压扁
        #expect(frames.buttons.minY > 0 && frames.buttons.maxY <= host.bounds.height)
        #expect(frames.buttons.height == row.height)
        #expect(frames.buttons.minX >= 0 && frames.buttons.maxX <= host.bounds.width && row.width <= host.bounds.width)
        // 全文都在滚动区里:内容和不套滚动时一样高,露出来的只是一截
        let scroll = try #require(scrollView(in: host))
        let document = try #require(scroll.documentView)
        #expect(abs(document.frame.height - plainHeight(lines(40), size)) <= 1)
        #expect(scroll.contentSize.height < document.frame.height / 2)
        // 露出来的末行是半截:看得出下面还有,不会把 40 行当成 13 行
        let line = (document.frame.height - size.blockInset * 2 + size.commandLineSpacing) / 40
        let shown = (scroll.contentSize.height - size.blockInset) / line
        #expect((0.3...0.7).contains(shown - shown.rounded(.down)), "露出 \(shown) 行")
    }

    @Test("滚到底之后换了一条长命令:从头显示,不停在上一条的位置")
    func newCommandStartsFromTop() throws {
        func view(_ name: String) -> some View {
            GateReasonText(GateReason("执行命令?\n" + (1...40).map { "\(name) \($0)" }.joined(separator: "\n"))).frame(width: 364)
        }
        let (host, window) = windowed(view("first"))
        defer { window.close() }
        let before = try #require(scrollView(in: host))
        before.contentView.scroll(to: NSPoint(x: 0, y: 200))
        #expect(before.contentView.bounds.minY == 200)

        host.rootView = view("second")
        host.layoutSubtreeIfNeeded()
        #expect(try #require(scrollView(in: host)).contentView.bounds.minY == 0)
    }
}
