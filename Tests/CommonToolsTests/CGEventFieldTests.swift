import CoreGraphics
import Foundation
import Testing
@testable import ComputerUse
@testable import CommonTools

/// 票 E2/E3:CGEvent 字段正确性——双击 click state 与打字 flags 清空。
/// 单测进程里合成事件会被系统静默丢弃,但事件构造与字段读取不受影响(不 post)。
@Suite("CGEvent 字段正确性")
struct CGEventFieldTests {
    private let source: CGEventSource? = CGEventSource(stateID: .hidSystemState)

    // MARK: - E2 双击 click state

    @Test("每次点击事件盖上 mouseEventClickState:第一击=1,第二击=2(down/up 都带)")
    func clickStateField() {
        let pairs: [(type: CGEventType, state: Int)] = [
            (.leftMouseDown, 1), (.leftMouseUp, 1), (.leftMouseDown, 2), (.leftMouseUp, 2),
        ]
        for pair in pairs {
            let event = CGEventPoster.makeClickEvent(
                source: source, type: pair.type,
                position: CGPoint(x: 100, y: 200), button: .left, clickState: pair.state)
            #expect(event != nil)
            #expect(event?.getIntegerValueField(.mouseEventClickState) == Int64(pair.state))
        }
    }

    @Test("击数→事件序列配对:双击产出 down/up(1), down/up(2),clickState 递增不串对")
    func clickSequencePairing() {
        let single = CGEventPoster.clickSequence(types: [.leftMouseDown, .leftMouseUp], clickCount: 1)
        #expect(single.map(\.clickState) == [1, 1])

        let double = CGEventPoster.clickSequence(types: [.leftMouseDown, .leftMouseUp], clickCount: 2)
        #expect(double.map(\.clickState) == [1, 1, 2, 2])
        #expect(double.map { $0.type == .leftMouseDown } == [true, false, true, false])
    }

    // MARK: - E3 打字事件清 flags

    @Test("unicode 直插事件 flags 显式为空:用户物理按住修饰键时打字不得变快捷键")
    func typeEventFlagsCleared() {
        for keyDown in [true, false] {
            let event = CGEventPoster.makeTypeEvent(source: source, keyDown: keyDown)
            #expect(event != nil)
            #expect(event?.flags == [])
        }
    }
}
