import AppKit
import SwiftUI
import Testing
@testable import StatusSurface

/// 放行卡的零件(浮窗的放行卡与对话窗口任务卡的放行条共用):理由的拆法、按钮的文案与高度、第三个按钮出不出现。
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

    @Test("三个按钮的文案:浮窗与对话窗口同一套")
    func buttonTitles() {
        #expect(GateButton.Role.deny.title == "拒绝")
        #expect(GateButton.Role.alwaysAllow.title == "始终允许")
        #expect(GateButton.Role.approve.title == "放行")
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
            size(GateButtons(size: .compact, shortcuts: false, deny: {}, alwaysAllow: alwaysAllow, approve: {})).width
        }
        let two = width(alwaysAllow: nil)
        let three = width(alwaysAllow: {})
        #expect(two > 40)
        #expect(three > two + 60)
    }

    @Test("命令块跟着命令变长:长命令折行后比短命令高")
    func commandBlockGrowsWithCommand() {
        let short = size(GateReasonText(GateReason("执行命令?\nls"), size: .compact).frame(width: 364)).height
        let long = size(GateReasonText(
            GateReason("执行命令?\n" + String(repeating: "find ~/Downloads -type f ", count: 10)), size: .compact
        ).frame(width: 364)).height
        #expect(long > short + 40)
    }
}
