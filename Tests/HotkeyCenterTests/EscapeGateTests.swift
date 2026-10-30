import Testing
@testable import HotkeyCenter

/// 会话期 Esc 的开关状态:会话进行中且没被让出才占用。
struct EscapeGateTests {
    @Test func enabledOnlyWhenWantedAndNotYielded() {
        var gate = EscapeGate()
        #expect(!gate.enabled)
        gate.wanted = true
        #expect(gate.enabled)
        gate.yielded += 1
        #expect(!gate.enabled)  // Agent 自己按 Esc 期间让出
        gate.yielded -= 1
        #expect(gate.enabled)
        gate.wanted = false
        #expect(!gate.enabled)
    }

    @Test func yieldOutlivingSessionStaysReleased() {
        var gate = EscapeGate(wanted: true)
        gate.yielded += 1
        gate.wanted = false  // 让出期间会话结束
        gate.yielded -= 1
        #expect(!gate.enabled)
    }
}
