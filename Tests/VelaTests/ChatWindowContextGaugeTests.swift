import AppKit
import SessionCore
import Testing
@testable import Session
@testable import Vela

/// 对话窗口顶栏右侧的上下文容量条(docs/design/chat-window.md「顶栏」):真窗口里照读屏看得到的件与位置验
@MainActor
@Suite("对话窗口顶栏的容量条", .windowTurn, .serialized, .timeLimit(.minutes(3)))
struct ChatWindowContextGaugeTests {
    private static let normal = NSSize(width: 440, height: 580)
    private static let narrow = NSSize(width: 360, height: 580)

    /// 一个来回,回复带着这份用量
    private func feed(input: Int, cached: Int?) throws -> ChatFeed {
        try ChatWindowFixture.conversation(rounds: 1, usage: TokenUsage(inputTokens: input, outputTokens: 10, cacheReadTokens: cached))
    }

    private func gauge(in probe: ChatWindowApprovalProbe) -> ChatWindowApprovalProbe.Item? {
        probe.items.first { $0.text.hasPrefix("上下文 ") }
    }

    /// 顶栏各件的位置,与列表让给顶栏的高
    private struct Header {
        let name: CGRect, status: CGRect, pin: CGRect, gauge: CGRect?
        let inset: CGFloat
    }

    private func header(_ feed: ChatFeed, size: NSSize, hasGauge: Bool) async throws -> Header {
        var found: Header?
        try await ChatWindowApprovalProbe.run(feed: feed, size: size) { probe in
            let status = feed.isRunning ? "正在处理…" : "在线"
            #expect(await probe.settles {
                probe.item("Vela") != nil && probe.item(status) != nil && probe.item("置顶对话窗口") != nil
                    && (gauge(in: probe) != nil) == hasGauge
            })
            found = Header(name: try #require(probe.item("Vela")).frame, status: try #require(probe.item(status)).frame,
                           pin: try #require(probe.item("置顶对话窗口")).frame, gauge: gauge(in: probe)?.frame,
                           inset: try #require(probe.list).contentInsets.top)
        }
        return try #require(found)
    }

    @Test("没有用量数据:顶栏没有这一列")
    func hiddenWithoutUsage() async throws {
        let bare = try ChatWindowFixture.conversation(rounds: 1)
        _ = try await header(bare, size: Self.normal, hasGauge: false)
    }

    @Test("有数据:读屏念得出占用、比例、压缩线与缓存命中;没报缓存就没有后一句,且与顶栏竖向居中")
    func readsUsageAndCache() async throws {
        try await ChatWindowApprovalProbe.run(feed: try feed(input: 24_000, cached: 21_120)) { probe in
            #expect(await probe.settles { gauge(in: probe) != nil })
            #expect(gauge(in: probe)?.text == "上下文 24K/1M,已用 2%;用到 80% 时自动压缩对话。缓存命中 88%")
        }
        try await ChatWindowApprovalProbe.run(feed: try feed(input: 200_000, cached: nil)) { probe in
            #expect(await probe.settles { gauge(in: probe) != nil })
            let found = try #require(gauge(in: probe))
            #expect(found.text == "上下文 200K/1M,已用 20%;用到 80% 时自动压缩对话。")
            let pin = try #require(probe.item("置顶对话窗口")).frame
            #expect(abs(found.frame.midY - pin.midY) <= 1, "\(found.frame) \(pin)")
        }
    }

    @Test("最窄 360、正在处理、数字最长:互不重叠、都在窗口内、没被挤窄;顶栏高度不变")
    func fitsAtMinimumWidth() async throws {
        let full = try feed(input: 999_900, cached: 999_900)
        full.turnBegan()
        let bare = try ChatWindowFixture.conversation(rounds: 1)
        bare.turnBegan()
        let narrow = try await header(full, size: Self.narrow, hasGauge: true)
        let wide = try await header(full, size: NSSize(width: 700, height: 580), hasGauge: true)
        let without = try await header(bare, size: Self.narrow, hasGauge: false)

        let gauge = try #require(narrow.gauge)
        #expect(gauge.minX >= max(narrow.name.maxX, narrow.status.maxX), "\(gauge) \(narrow.name) \(narrow.status)")
        #expect(gauge.maxX <= narrow.pin.minX, "\(gauge) \(narrow.pin)")
        for frame in [narrow.name, narrow.status, narrow.pin, gauge] {
            #expect(frame.minX >= 0 && frame.maxX <= Self.narrow.width && frame.minY >= 0, "\(frame)")
        }
        // 窄窗里与宽窗里一样大 = 没截断、没换行
        #expect(narrow.name.size == wide.name.size)
        #expect(narrow.status.size == wide.status.size)
        #expect(gauge.size == wide.gauge?.size)
        #expect(narrow.inset == without.inset)
        #expect(narrow.pin == without.pin)
        #expect(narrow.name == without.name)
    }

    @Test("有容量条时置顶仍点得到")
    func pinStillClickable() async throws {
        try await ChatWindowApprovalProbe.run(feed: try feed(input: 999_900, cached: 999_900), size: Self.narrow) { probe in
            #expect(await probe.settles { gauge(in: probe) != nil })
            try await probe.clickWhenReady("置顶对话窗口")
            #expect(await probe.settles { probe.item("取消置顶") != nil })
        }
    }
}
