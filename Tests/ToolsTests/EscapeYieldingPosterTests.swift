import Foundation
import Testing
@testable import Tools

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
        var canPostEvents: Bool { true }
        func pressKeyChord(_ key: String) async -> Bool { log.add("press:\(key)"); return true }
        func click(x: Double, y: Double, button: String, clickCount: Int) async -> Bool { true }
        func moveMouse(x: Double, y: Double) async -> Bool { true }
        func scroll(dyLines: Double) async -> Bool { true }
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
}
