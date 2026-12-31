import AppKit
import SwiftUI
import Testing
@testable import StatusSurface

/// 拖动状态浮窗:拖到哪儿就在哪儿、整张留在屏里、下次还在,双击回到底部中间
@MainActor
@Suite("拖动状态浮窗")
struct PanelDragTests {
    private static let screen = NSRect(x: 0, y: 0, width: 1600, height: 1000)

    @Test("拖到右上角:小条与大卡都贴着右上角;换一块小屏还在右上角")
    func placeHugsTheCorner() {
        let place = PanelPlace(card: NSRect(x: 1500, y: 990, width: 200, height: 50), in: Self.screen)
        for size in [CGSize(width: 200, height: 50), CGSize(width: 460, height: 400)] {
            for screen in [Self.screen, NSRect(x: 1600, y: 100, width: 1000, height: 600)] {
                let origin = place.origin(of: size, in: screen)
                #expect(origin.x + size.width == screen.maxX - PanelPlace.edgeMargin)
                #expect(origin.y + size.height == screen.maxY - PanelPlace.edgeMargin)
            }
        }
    }

    @Test("拖了就挪过去并存下来;重建后还在那儿;双击回到底部中间")
    func dragMovesSavesAndResets() throws {
        var saved: PanelPlace?
        let store = PanelPlaceStore(load: { saved }, save: { saved = $0 })
        let pointer = FakePointer()

        /// 建一扇浮窗,内容挂上一扇不上屏的真窗口
        func open() throws -> (StatusPanelController, NSWindow) {
            let factory = FakePanelFactory()
            let controller = StatusPanelController(
                scheduler: ManualScheduler(), factory: factory, targetFrame: { Self.screen },
                pointerPoller: FakePointerPoller(), pointerLocation: { pointer.location }, placeStore: store)
            controller.show(.thinking(detail: "查日程"))
            let window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = try #require(factory.contentViews.first)
            window.contentView?.needsLayout = true
            window.contentView?.layoutSubtreeIfNeeded()
            return (controller, window)
        }

        let (controller, window) = try open()
        let home = window.frame
        #expect(abs(home.midX - Self.screen.midX) < 1)

        controller.model.onGrip(.pressed)
        pointer.location = NSPoint(x: -300, y: 400)
        controller.model.onGrip(.moved)
        controller.model.onGrip(.released)
        #expect(abs(window.frame.minX - (home.minX - 300)) < 1 && abs(window.frame.minY - (home.minY + 400)) < 1)
        #expect(saved != nil)

        let (_, reopened) = try open()
        #expect(abs(reopened.frame.minX - window.frame.minX) < 1 && abs(reopened.frame.minY - window.frame.minY) < 1)

        controller.model.onGrip(.doubleClicked)
        #expect(window.frame == home)
        #expect(saved == nil)
    }
}
