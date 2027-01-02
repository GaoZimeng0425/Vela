import AppKit
import Session
import Testing
import TestWaits
@testable import Vela

@Suite("PointingToolbarOnDemand", .windowTurn, .timeLimit(.minutes(5)))
@MainActor
struct PointingToolbarOnDemandTests {
    private let panel = FakeToolbarPanel(contentSize: CGSize(width: 120, height: 44))

    private func toolbar() -> PointingToolbar {
        let panel = panel
        let toolbar = PointingToolbar(makePanel: { _ in panel })
        toolbar.place { NSRect(origin: CGPoint(x: 2000, y: 100), size: $0) }
        return toolbar
    }

    @Test("用到才显示:说话时先收着,装填了工具才浮出;对话窗口的胶囊照旧直接浮")
    func staysHiddenUntilAToolIsLoaded() {
        let bar = toolbar()
        bar.begin(keyLabels: [:], mode: .voice, onDemand: true)
        #expect(!panel.isVisible)
        bar.setLoaded(.selector)
        bar.setLoaded(nil) // 卸下不收
        #expect(panel.isVisible)
        bar.end()
        bar.begin(keyLabels: [:], mode: .chat, onDemand: true)
        #expect(panel.isVisible)
    }

    @Test("拔掉显示器后:落在所有屏之外的工具栏挪回第一块屏底部中央")
    func movesBackWhenItsScreenIsGone() {
        let bar = toolbar()
        bar.begin(keyLabels: [:], mode: .chat)
        bar.screensChanged(visibleFrames: [NSRect(x: 0, y: 0, width: 1000, height: 800)])
        #expect(panel.frames.last?.midX == 500)
    }
}
