import Foundation
import Testing
@testable import Plugins

@Suite("PluginSupervision:退避的账")
struct PluginSupervisionTests {
    private let start = Date(timeIntervalSince1970: 1_000_000)

    private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    @Test("十分钟窗口:更早的失败不算数")
    func window() {
        var supervision = PluginSupervision()
        for seconds in [0.0, 200, 400, 500] {
            supervision.failed("x", at: at(seconds))
        }
        #expect(supervision.failure?.attempt == 4)
        supervision.failed("x", at: at(700))
        #expect(supervision.failure?.attempt == 4)
        #expect(supervision.failure?.retryAt != nil)
    }

    /// 接入过、10 秒没来领、断开了;之后 `reconnect` 那一刻又接上
    private func dropped(reconnect: TimeInterval?) -> PluginSupervision {
        var supervision = PluginSupervision()
        supervision.failed("x", at: at(0))
        supervision.launched(1, at: at(1))
        supervision.note(.holding, at: at(2))
        supervision.note(.released, at: at(3))
        supervision.expire(at: at(20))
        if let reconnect { supervision.note(.holding, at: at(reconnect)) }
        return supervision
    }

    @Test("断开之后跑稳从再接入那一刻算起")
    func stableAfterReconnect() {
        var soon = dropped(reconnect: 400)
        soon.failed("x", at: at(500))
        #expect(soon.failure?.attempt == 2)
        var later = dropped(reconnect: 200)
        later.failed("x", at: at(500))
        #expect(later.failure?.attempt == 1)
        var never = dropped(reconnect: nil)
        never.failed("x", at: at(400))
        #expect(never.failure?.attempt == 2)
    }
}
