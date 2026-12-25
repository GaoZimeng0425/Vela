import AgentCore
import Foundation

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

    // 票 A-3:转发新档位(Esc 让出逻辑只关乎键盘,定投/Secure Input 直通内层)
    public var secureInputActive: Bool { inner.secureInputActive }

    public func targetedClick(pid: pid_t, x: Double, y: Double, button: String, clickCount: Int) async -> Bool {
        await inner.targetedClick(pid: pid, x: x, y: y, button: button, clickCount: clickCount)
    }

    // 定向的不经全局热键,不必让出打断键
    public func targetedKeyChord(_ key: String, pid: pid_t) async -> Bool {
        await inner.targetedKeyChord(key, pid: pid)
    }

    public func targetedText(_ text: String, pid: pid_t) async -> Bool {
        await inner.targetedText(text, pid: pid)
    }

    public func targetedScroll(pid: pid_t, x: Double, y: Double, dyLines: Double) async -> Bool {
        await inner.targetedScroll(pid: pid, x: x, y: y, dyLines: dyLines)
    }

    static let escapeKeyCode: UInt8 = 0x35
}
