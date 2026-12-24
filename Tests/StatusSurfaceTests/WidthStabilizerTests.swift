import CoreGraphics
import Testing
@testable import StatusSurface

/// 宽度稳定策略(纯逻辑):历史最大宽度,永不收缩,会话边界重置。
struct WidthStabilizerTests {
    @Test func growsWithMeasuredWidths() {
        var s = WidthStabilizer()
        #expect(s.stableWidth == 0)
        s.note(120)
        #expect(s.stableWidth == 120)
        s.note(80) // partial→终稿变短:不收缩
        #expect(s.stableWidth == 120)
        s.note(200)
        #expect(s.stableWidth == 200)
    }

    @Test func resetRestartsAccumulation() {
        var s = WidthStabilizer()
        s.note(300)
        s.reset()
        #expect(s.stableWidth == 0)
        s.note(50)
        #expect(s.stableWidth == 50) // 新会话从当前内容重新积累
    }

    @Test func ignoresNonPositiveMeasurements() {
        var s = WidthStabilizer()
        s.note(0)
        s.note(-5)
        #expect(s.stableWidth == 0)
    }
}

/// CaptionModel 会话边界语义(宽度稳定策略的载体)
@MainActor
struct CaptionModelTests {
    @Test func beginDictationClearsPreviousSession() {
        let m = CaptionModel()
        m.note(width: 300)
        m.show(.error("旧错误"))
        m.beginSession()
        #expect(m.text == "")
        #expect(m.stableMinWidth == 0)
        #expect(!m.gateOpen)
    }

    @Test func noteOnlyRaisesStableWidth() {
        let m = CaptionModel()
        m.note(width: 100)
        #expect(m.stableMinWidth == 100)
        m.note(width: 40)
        #expect(m.stableMinWidth == 100)
    }

    @Test func endSessionClearsContent() {
        let m = CaptionModel()
        m.show(.error("boom"))
        m.note(width: 250)
        m.endSession()
        #expect(m.text == "")
        #expect(m.stableMinWidth == 0)
    }

    @Test("几件一起等放行:写件数,是待放行的样子,不是放行卡;恰好一件才是放行卡,写它的理由")
    func approvalForms() {
        let m = CaptionModel()
        m.show(.awaitingApproval(.several(count: 3)))
        #expect(m.form == .approvalCount)
        #expect(m.text == "3 件在等放行:在对话窗口里处理")
        m.show(.awaitingApproval(.one(reason: "执行命令?\nls")))
        #expect(m.form == .approvalCard)
        #expect(m.text == "执行命令?\nls")
    }

    @Test func heardClearedOnNewSessionAndEnd() {
        let m = CaptionModel()
        m.heard = "打开微信"
        m.beginSession()
        #expect(m.heard == nil)
        m.heard = "再来"
        m.endSession()
        #expect(m.heard == nil)
    }
}
