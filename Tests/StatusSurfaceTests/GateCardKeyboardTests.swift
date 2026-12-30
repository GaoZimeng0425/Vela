import AppKit
import SwiftUI
import Testing
@testable import StatusSurface

/// 浮窗上的放行卡:回车不放行(放行的可能是任意命令,不能当默认按钮),Esc 是拒绝(ADR-0025)
@MainActor
@Suite("放行卡键盘", .serialized, .timeLimit(.minutes(5)))
struct GateCardKeyboardTests {
    enum Key: CaseIterable {
        case enter, keypadEnter, escape

        var event: (code: UInt16, characters: String) {
            switch self {
            case .enter: (36, "\r")
            case .keypadEnter: (76, "\u{3}")
            case .escape: (53, "\u{1b}")
            }
        }
    }

    @Test("按键直接送到浮窗上:回车、小键盘回车没有反应,Esc 拒绝", arguments: Key.allCases)
    func keys(key: Key) throws {
        _ = NSApplication.shared
        let factory = GatePanelSizingTests.RecordingRealFactory()
        let controller = StatusPanelController(scheduler: ManualScheduler(), factory: factory, targetFrame: { PanelRequest.primaryScreen()?.visibleFrame })
        controller.announce = { _ in }
        var decisions: [Bool] = []
        controller.gateChoices = choices(deny: { decisions.append(false) }, approve: { decisions.append(true) })
        controller.show(.awaitingApproval(.one(reason: "执行命令?\nls")))
        let panel = try #require(factory.panel)
        defer { panel.orderOut(nil) }
        // 快捷键要等 SwiftUI 摆好按钮才登记上;转二十拍,每拍 10 毫秒
        for _ in 0..<20 { CFRunLoopRunInMode(.defaultMode, 0.01, false); panel.contentView?.layoutSubtreeIfNeeded() }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let event = try #require(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, characters: key.event.characters, charactersIgnoringModifiers: key.event.characters, isARepeat: false, keyCode: key.event.code))
            panel.sendEvent(event)
        }
        #expect(decisions == (key == .escape ? [false] : []))
    }
}
