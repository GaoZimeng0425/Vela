import Testing
import CoreGraphics
@testable import StatusSurface

/// 宽度稳定策略(纯逻辑):历史最大宽度,永不收缩,会话边界重置。
struct WidthStabilizerTests {
    @Test func growsWithMeasuredWidths() {
        var s = WidthStabilizer()
        #expect(s.stableWidth == 0)
        s.note(120)
        #expect(s.stableWidth == 120)
        s.note(80)   // partial→终稿变短:不收缩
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
        #expect(s.stableWidth == 50)  // 新会话从当前内容重新积累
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
        m.form = .error
        m.text = "旧错误"
        m.beginSession(text: "新")
        #expect(m.text == "新")
        #expect(m.stableMinWidth == 0)
        #expect(!m.showGateButtons)  // form 由控制器按形态设置,模型只清内容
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
        m.form = .error
        m.text = "boom"
        m.note(width: 250)
        m.endSession()
        #expect(m.text == "")
        #expect(m.stableMinWidth == 0)
    }

    // MARK: 工具滚动列表(工单 07 拍板 #3:最近 3 条)

    @Test func pushToolLineKeepsLastThree() {
        let m = CaptionModel()
        m.pushToolLine("1")
        m.pushToolLine("2")
        m.pushToolLine("3")
        m.pushToolLine("4")
        #expect(m.toolLines == ["2", "3", "4"])
    }

    @Test func sessionBoundaryClearsToolHistory() {
        let m = CaptionModel()
        m.pushToolLine("[1/2] look")
        m.beginSession(text: "新会话")
        #expect(m.toolLines.isEmpty)
        m.pushToolLine("[1/2] look")
        m.endSession()
        #expect(m.toolLines.isEmpty)
    }

    @Test func heardClearedOnNewSessionAndEnd() {
        let m = CaptionModel()
        m.heard = "打开微信"
        m.beginSession(text: "")
        #expect(m.heard == nil)
        m.heard = "再来"
        m.endSession()
        #expect(m.heard == nil)
    }
}
