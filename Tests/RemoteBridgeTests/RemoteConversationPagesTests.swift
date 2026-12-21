import Foundation
import RemoteBridge
import RemoteBridgeProto
import Testing
@testable import RemoteBridge

/// 快照截取与翻页取页(纯函数,RemoteConversationPages):整轮取、至少 limit、一轮超上限截在更早的一端、more 准确。
/// 块的划分由适配器按 ChatTurns 算好交进来,这里用行号造
@Suite("Remote conversation pages", .timeLimit(.minutes(1)))
struct RemoteConversationPagesTests {

    /// 造一行(分组字段只用于认行号,取页不改它)
    private static func row(_ id: Int64) -> Vela_Remote_V1_Row { .with { $0.id = id } }

    /// 两轮:轮 A 行 1–3,轮 B 行 4–6;块首 1 与 4
    private static var twoTurns: ([Vela_Remote_V1_Row], Set<Int64>) {
        ([1, 2, 3, 4, 5, 6].map(Self.row), [1, 4])
    }

    @Test("整轮取:起点挪到那一轮的开头(不把一轮切成两半);快照那页收满了、起点前面还有就 more")
    func takesWholeTurn() throws {
        let (rows, blocks) = Self.twoTurns
        // before_id = 4(轮 B 的开头):它之前的就是整轮 A,起点落在轮 A 的开头
        let page = try #require(RemoteConversationPages.page(before: 4, limit: 2, rows: rows, blockStarts: blocks))
        #expect(page.rows.map(\.id) == [1, 2, 3])
        #expect(!page.more)
        // before_id = 6:带轮 B 的开头就能凑够 limit=2,起点落在轮 B 开头;但轮 A 还在前面没带 → more
        let exact = try #require(RemoteConversationPages.page(before: 6, limit: 2, rows: rows, blockStarts: blocks))
        #expect(exact.rows.map(\.id) == [4, 5])
        #expect(exact.more)
    }

    @Test("至少 limit 行:起点跨块往前凑")
    func crossesBlocksForLimit() throws {
        let (rows, blocks) = Self.twoTurns
        let page = try #require(RemoteConversationPages.page(before: 6, limit: 4, rows: rows, blockStarts: blocks))
        #expect(page.rows.map(\.id) == [1, 2, 3, 4, 5])
        #expect(!page.more)
    }

    @Test("一轮本身超过上限:按上限截断,截在更早的一端(留下紧挨 before 的那截);more 为真")
    func oversizedTurnTruncatedAtEarlierEnd() throws {
        // 一轮 1–600,块首 1
        let rows = (1...600).map(Self.row)
        let blocks: Set<Int64> = [1]
        // 首份快照 limit 500:留下紧挨末尾的 500 行(101–600),更早的留给翻页
        let snapshot = try #require(RemoteConversationPages.snapshotPage(limit: 500, rows: rows, blockStarts: blocks))
        #expect(snapshot.rows.map(\.id) == Array(101...600))
        #expect(snapshot.more)
        // 翻页:before_id = 101 → 截出更早的 500 行(0 不在,块首 1 起只有 100 行……取到头)
        let page = try #require(RemoteConversationPages.page(before: 101, limit: 500, rows: rows, blockStarts: blocks))
        #expect(page.rows.map(\.id) == Array(1...100))
        #expect(!page.more)
        // 翻到 1:没有了
        let atHead = try #require(RemoteConversationPages.page(before: 1, limit: 500, rows: rows, blockStarts: blocks))
        #expect(atHead.rows.isEmpty)
        #expect(!atHead.more)
    }

    @Test("more 准确:起点前面还有行就 true,带齐了(或翻到头)false")
    func moreAccuracy() throws {
        let (rows, blocks) = Self.twoTurns
        // before_id = 2:只带得了轮 A 开头那一行,起点就是 1,前面没有了
        #expect(!(try #require(RemoteConversationPages.page(before: 2, limit: 50, rows: rows, blockStarts: blocks))).more)
        #expect(!(try #require(RemoteConversationPages.page(before: 1, limit: 50, rows: rows, blockStarts: blocks))).more)
        #expect((try #require(RemoteConversationPages.snapshotPage(limit: 3, rows: rows, blockStarts: blocks))).more)
        #expect(!(try #require(RemoteConversationPages.snapshotPage(limit: 50, rows: rows, blockStarts: blocks))).more)
    }

    @Test("快照:末尾至少 limit 行,起点挪到块的开头;不满 limit 的列表整份带上")
    func snapshotPageTakesTail() throws {
        let (rows, blocks) = Self.twoTurns
        let page = try #require(RemoteConversationPages.snapshotPage(limit: 2, rows: rows, blockStarts: blocks))
        #expect(page.rows.map(\.id) == [4, 5, 6])
        #expect(page.more)
        let short = try #require(RemoteConversationPages.snapshotPage(limit: 50, rows: Array(rows.prefix(2)), blockStarts: [1]))
        #expect(short.rows.map(\.id) == [1, 2])
        #expect(!short.more)
    }

    @Test("limit 的缺省与上限:0 = 默认 50,超过 500 按 500")
    func limitClamp() {
        #expect(RemoteConversationService.clampLimit(0) == 50)
        #expect(RemoteConversationService.clampLimit(-3) == 50)
        #expect(RemoteConversationService.clampLimit(7) == 7)
        #expect(RemoteConversationService.clampLimit(600) == 500)
    }
}
