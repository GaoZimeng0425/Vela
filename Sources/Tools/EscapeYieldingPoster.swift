import Foundation
import AgentCore

/// 无修饰的 Esc 先让出会话期打断键再发(组装层注入让出动作):Vela 在会话期把 Esc 注册成全局打断键,
/// 合成的 Esc 与真键盘走同一条路,不让出就会被自己截走——目标应用收不到,本场还被打断。
public struct EscapeYieldingPoster: EventSynthesizing {
    public typealias Yield = @Sendable (_ body: @Sendable () async -> Bool) async -> Bool

    private let inner: EventSynthesizing
    private let yield: Yield

    public init(inner: EventSynthesizing = CGEventPoster(), yield: @escaping Yield) {
        self.inner = inner
        self.yield = yield
    }

    public var canPostEvents: Bool { inner.canPostEvents }

    public func pressKeyChord(_ key: String) async -> Bool {
        guard let chord = KeyChord.parse(key), chord.modifiers.isEmpty, chord.mainKeyCode == Self.escapeKeyCode else {
            return await inner.pressKeyChord(key)
        }
        let inner = self.inner
        return await yield { await inner.pressKeyChord(key) }
    }

    public func click(x: Double, y: Double, button: String, clickCount: Int) async -> Bool {
        await inner.click(x: x, y: y, button: button, clickCount: clickCount)
    }

    public func moveMouse(x: Double, y: Double) async -> Bool { await inner.moveMouse(x: x, y: y) }

    public func scroll(dyLines: Double) async -> Bool { await inner.scroll(dyLines: dyLines) }

    static let escapeKeyCode: UInt8 = 0x35
}
