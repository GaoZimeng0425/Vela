import AppKit
import SessionCore
import Testing
@testable import Session
@testable import Vela

/// 对话窗口顶栏的上下文容量条(docs/design/chat-window.md「顶栏」):真窗口里照读屏看得到的件与位置验
@MainActor
@Suite("对话窗口顶栏的容量条", .windowTurn, .serialized, .timeLimit(.minutes(5)))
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
        let close: CGRect, pin: CGRect, gauge: CGRect?
        let inset: CGFloat
    }

    private func header(_ feed: ChatFeed, size: NSSize, hasGauge: Bool) async throws -> Header {
        var found: Header?
        try await ChatWindowApprovalProbe.run(feed: feed, size: size) { probe in
            #expect(await probe.settles { probe.item("置顶对话窗口") != nil && (gauge(in: probe) != nil) == hasGauge })
            found = Header(close: try #require(ChatWindowFixture.closeButton(in: probe.window)),
                           pin: try #require(probe.item("置顶对话窗口")).frame, gauge: gauge(in: probe)?.frame,
                           inset: try #require(probe.list).contentInsets.top)
        }
        return try #require(found)
    }

    @Test("顶栏没有名字与在线状态;没有用量数据时左边空着,正在处理也不写字")
    func noNameNoStatus() async throws {
        for running in [false, true] {
            let bare = try ChatWindowFixture.conversation(rounds: 1)
            if running { bare.turnBegan() }
            try await ChatWindowApprovalProbe.run(feed: bare) { probe in
                #expect(await probe.settles { probe.item("置顶对话窗口") != nil })
                #expect(gauge(in: probe) == nil)
                #expect(probe.items.filter { ["Vela", "在线", "正在处理…"].contains($0.text) }.isEmpty)
            }
        }
    }

    @Test("有数据:读屏念得出占用、比例、压缩线与缓存命中;没报缓存就没有后一句")
    func readsUsageAndCache() async throws {
        try await ChatWindowApprovalProbe.run(feed: try feed(input: 24_000, cached: 21_120)) { probe in
            #expect(await probe.settles { gauge(in: probe) != nil })
            #expect(gauge(in: probe)?.text == "上下文 24K/1M,已用 2%;用到 80% 时自动压缩对话。缓存命中 88%")
        }
        try await ChatWindowApprovalProbe.run(feed: try feed(input: 200_000, cached: nil)) { probe in
            #expect(await probe.settles { gauge(in: probe) != nil })
            #expect(gauge(in: probe)?.text == "上下文 200K/1M,已用 20%;用到 80% 时自动压缩对话。")
        }
    }

    @Test("悬停提示多一句离自动压缩还有多少;到了或过了线说下一步就压")
    func hintTellsRemaining() {
        func hint(_ used: Int) -> String {
            ContextGauge(usage: ContextUsage(used: used, window: 1_000_000, cachedPercent: 88)).hint
        }
        #expect(hint(24_000) == "上下文 24K/1M,已用 2%;用到 80% 时自动压缩对话。再用 776K 会自动压缩。缓存命中 88%")
        #expect(hint(800_000) == "上下文 800K/1M,已用 80%;用到 80% 时自动压缩对话。下一步会自动压缩。缓存命中 88%")
        #expect(hint(900_000).contains("下一步会自动压缩"))
    }

    @Test("关闭键、容量条、置顶在同一条线上;顶栏只有一行")
    func alignedInOneLine() async throws {
        let found = try await header(try feed(input: 24_000, cached: 21_120), size: Self.normal, hasGauge: true)
        let gauge = try #require(found.gauge)
        #expect(abs(gauge.midY - found.close.midY) <= 1, "\(gauge) \(found.close)")
        #expect(abs(found.pin.midY - found.close.midY) <= 1, "\(found.pin) \(found.close)")
        #expect(abs(found.inset - 72) <= 0.5, "\(found.inset)") // 顶栏 48,过渡再往下伸 24
    }

    @Test("最窄 360、数字最长:互不重叠、都在窗口内、没被挤窄;顶栏高度与没有数据时一样")
    func fitsAtMinimumWidth() async throws {
        let full = try feed(input: 999_900, cached: 999_900)
        let narrow = try await header(full, size: Self.narrow, hasGauge: true)
        let wide = try await header(full, size: NSSize(width: 700, height: 580), hasGauge: true)
        let without = try await header(try ChatWindowFixture.conversation(rounds: 1), size: Self.narrow, hasGauge: false)

        let gauge = try #require(narrow.gauge)
        #expect(gauge.minX >= narrow.close.maxX + 8, "\(gauge) \(narrow.close)")
        #expect(gauge.maxX <= narrow.pin.minX, "\(gauge) \(narrow.pin)")
        #expect(narrow.pin.maxX <= Self.narrow.width)
        #expect(gauge.size == wide.gauge?.size) // 窄窗里与宽窗里一样大 = 没截断、没换行
        #expect(narrow.inset == without.inset)
        #expect(narrow.pin == without.pin, "\(narrow.pin) \(without.pin)")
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
