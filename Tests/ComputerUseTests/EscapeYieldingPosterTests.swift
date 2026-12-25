import Foundation
import Testing
@testable import ComputerUse

/// Agent 自己按无修饰的 Esc 时,先让出会话期的打断键(否则被 Vela 截走、还打断本场)。
struct EscapeYieldingPosterTests {
    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ s: String) { lock.withLock { items.append(s) } }
        var all: [String] { lock.withLock { items } }
    }

    struct Inner: EventSynthesizing {
        let log: Log
        var secureActive = false
        var canPostEvents: Bool { true }
        var secureInputActive: Bool { secureActive }
        func pressKeyChord(_ key: String) async -> Bool { log.add("press:\(key)"); return true }
        func click(x: Double, y: Double, button: String, clickCount: Int) async -> Bool { true }
        func moveMouse(x: Double, y: Double) async -> Bool { true }
        func scroll(dyLines: Double) async -> Bool { true }
        func targetedClick(pid: pid_t, x: Double, y: Double, button: String, clickCount: Int) async -> Bool {
            log.add("targeted:\(pid)")
            return true
        }

        func targetedKeyChord(_ key: String, pid: pid_t) async -> Bool { log.add("tkey:\(key)"); return true }
        func targetedText(_ text: String, pid: pid_t) async -> Bool { log.add("ttext:\(text)"); return true }
        func targetedScroll(pid: pid_t, x: Double, y: Double, dyLines: Double) async -> Bool { log.add("tscroll"); return true }
    }

    private func poster(_ log: Log) -> EscapeYieldingPoster {
        EscapeYieldingPoster(inner: Inner(log: log)) { body in
            log.add("yield-begin")
            let ok = await body()
            log.add("yield-end")
            return ok
        }
    }

    @Test func bareEscapeYields() async {
        let log = Log()
        #expect(await poster(log).pressKeyChord("esc"))
        #expect(log.all == ["yield-begin", "press:esc", "yield-end"])
    }

    @Test func otherKeysAndModifiedEscapeDoNotYield() async {
        let log = Log()
        let p = poster(log)
        _ = await p.pressKeyChord("enter")
        _ = await p.pressKeyChord("cmd+escape")
        #expect(log.all == ["press:enter", "press:cmd+escape"])
    }

    // 票 A-3 评审 P1-1:转发链锁死——丢掉转发会静默走协议默认(定向=不支持/
    // Secure Input=未开启),全套件仍绿;此测试专逮这个坑复发。
    @Test func forwardsTargetedClickAndSecureInput() async {
        let log = Log()
        let p = poster(log)
        #expect(await p.targetedClick(pid: 4242, x: 1, y: 2, button: "left", clickCount: 1))
        #expect(log.all == ["targeted:4242"])
        #expect(p.secureInputActive == false)
    }

    @Test func forwardsBackgroundPostsWithoutYielding() async {
        let log = Log()
        let p = poster(log)
        #expect(await p.targetedKeyChord("esc", pid: 1))
        #expect(await p.targetedText("a", pid: 1))
        #expect(await p.targetedScroll(pid: 1, x: 0, y: 0, dyLines: 1))
        #expect(log.all == ["tkey:esc", "ttext:a", "tscroll"])
    }
}
