import Foundation
import Testing
@testable import AgentCore

/// 总账(ADR-0024 4.8 第 1、2 条):序号、标记、两个投影。
@Suite("Conversation 总账")
struct ConversationLedgerTests {
    private func obs(_ text: String, image: Bool = false) -> ConversationItem {
        .observation(Observation(text: text, imageJPEG: image ? Data([1]) : nil))
    }

    private func result(_ id: String, _ text: String) -> ConversationItem {
        .toolResult(callID: id, name: "k", result: .success(text))
    }

    private func call(_ id: String) -> ConversationItem {
        .assistant(AssistantMessage(text: "", calls: [ToolCall(id: id, name: "k", args: [:])]))
    }

    /// 重构前 `compactedForModel` 的原样实现(按下标的旧算法),作为行为不变的对照。
    private func legacyCompacted(_ items: [ConversationItem], keep: Int) -> [ConversationItem] {
        let observationIndices = items.indices.filter {
            if case .observation = items[$0] { return true }
            return false
        }
        let dropped = Set(observationIndices.dropLast(keep))
        return items.indices.filter { !dropped.contains($0) }.map { items[$0] }
    }

    // MARK: - 行为不变

    @Test("对照:只有 append 时,模型投影与旧 compactedForModel 逐字相同", arguments: [0, 1, 2, 5])
    func modelProjectionMatchesLegacy(keep: Int) {
        let cases: [[ConversationItem]] = [
            [],
            [.user("u")],
            [obs("a"), obs("b"), obs("c")],
            [.user("用户说:记一条"), obs("第一屏", image: true), call("c1"), result("c1", "已打开"), obs("第二屏", image: true)],
            [.user("u1"), obs("o1"), .assistant(AssistantMessage(text: "a1")), .user("u2"), obs("o2"), call("c2"),
             result("c2", "r2"), obs("o3"), .assistant(AssistantMessage(text: "完成"))],
            (1...20).map { $0 % 3 == 0 ? obs("o\($0)") : .user("u\($0)") },
        ]
        for items in cases {
            #expect(Conversation(items: items).compactedForModel(keepingLatestObservations: keep)
                    == legacyCompacted(items, keep: keep))
        }
    }

    @Test("对照:逐条 append 长出来的账,与一次建好的账投影相同")
    func incrementalAppendMatches() {
        let items: [ConversationItem] = [.user("u"), obs("o1"), call("c"), result("c", "r"), obs("o2")]
        let grown = items.reduce(Conversation()) { $0.appending($1) }
        #expect(grown == Conversation(items: items))
        #expect(grown.compactedForModel() == legacyCompacted(items, keep: 1))
        #expect(grown.items == items)
    }

    // MARK: - 序号

    @Test("序号从 1 起连续,append 接着编")
    func sequentialSeqs() {
        var log = Conversation(items: [.user("a"), .user("b")])
        log.append(.user("c"))
        #expect(log.entries.map(\.seq) == [1, 2, 3])
        #expect(log.nextSeq == 4)
        #expect(Conversation().nextSeq == 1)
    }

    @Test("从条目重建:允许缺口,拒绝不递增")
    func rebuildValidatesOrder() throws {
        let gap = try Conversation(entries: [
            LedgerEntry(seq: 5, kind: .item(.user("a"), .append)),
            LedgerEntry(seq: 9, kind: .item(.user("b"), .append)),
        ])
        #expect(gap.nextSeq == 10)
        #expect(throws: LedgerOrderError(seq: 3, previousSeq: 5)) {
            try Conversation(entries: [
                LedgerEntry(seq: 5, kind: .item(.user("a"), .append)),
                LedgerEntry(seq: 3, kind: .item(.user("b"), .append)),
            ])
        }
    }

    @Test("Codable 往返保留序号与标记;序号乱了解码失败")
    func codableRoundTrip() throws {
        let log = Conversation(items: [.user("u"), obs("o"), .user("v")])
            .appendingReplacement(.user("摘要"), covering: [1, 2])
            .appendingReplacement(.user("短版"), covering: [3])
        let data = try JSONEncoder().encode(log)
        #expect(try JSONDecoder().decode(Conversation.self, from: data) == log)

        let broken = try JSONEncoder().encode(["entries": [
            LedgerEntry(seq: 2, kind: .item(.user("a"), .append)),
            LedgerEntry(seq: 2, kind: .item(.user("b"), .append)),
        ]])
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(Conversation.self, from: broken) }
    }

    // MARK: - replace 折叠

    @Test("replace 盖多条:先追加留底清单,模型视图里那段换成这一条,位置在被盖那段处")
    func replaceFoldsRange() {
        let log = Conversation(items: [.user("u1"), .user("u2"), .user("u3"), .user("u4")])
            .appendingReplacement(.user("检查点"), covering: [1, 2, 3])
        #expect(log.entries.suffix(2).map(\.kind) == [
            .coverList([1, 2, 3]),
            .item(.user("检查点"), .replace(firstSeq: 1, lastSeq: 3)),
        ])
        #expect(log.compactedForModel() == [.user("检查点"), .user("u4")])
    }

    @Test("replace 只盖一条:不写留底清单,在原位顶替(瘦身短版紧跟它的工具调用)")
    func replaceSingleInPlace() {
        let log = Conversation(items: [.user("u"), call("c"), result("c", "很长很长"), .user("v")])
            .appendingReplacement(result("c", "短版,完整见 #3"), covering: [3])
        #expect(log.entries.last?.kind == .item(result("c", "短版,完整见 #3"), .replace(firstSeq: 3, lastSeq: 3)))
        #expect(log.compactedForModel() == [.user("u"), call("c"), result("c", "短版,完整见 #3"), .user("v")])
    }

    @Test("原样投影忽略 replace 与留底:被盖的条目仍在账上、仍给人看")
    func verbatimIgnoresReplace() {
        let items: [ConversationItem] = [.user("u1"), .user("u2"), .user("u3")]
        let log = Conversation(items: items).appendingReplacement(.user("检查点"), covering: [1, 2])
        #expect(log.items == items)
        #expect(log.entries.count == 5)
    }

    @Test("按序号认而非下标:替换进来的条目序号大、位置靠前,再被盖时照样认得")
    func foldsBySeqNotIndex() {
        // 1..4 → 检查点 #6(留底 #5)盖 1、2;视图 [#6, #3, #4]
        // 再压一次:盖 #6 与 #3(按视图顺序,序号不单调),新检查点 #8(留底 #7)
        let log = Conversation(items: [.user("u1"), .user("u2"), .user("u3"), .user("u4")])
            .appendingReplacement(.user("检查点一"), covering: [1, 2])
            .appendingReplacement(.user("检查点二"), covering: [6, 3])
        #expect(log.entries.map(\.seq) == [1, 2, 3, 4, 5, 6, 7, 8])
        #expect(log.compactedForModel() == [.user("检查点二"), .user("u4")])
    }

    @Test("被盖序号已不在账上(旧段清理掉了)时跳过,其余照盖")
    func missingCoveredSeqsSkipped() throws {
        // 模拟 #1、#2 随旧段删掉:账从 #3 开始,检查点清单仍列着 1、2、3
        let log = try Conversation(entries: [
            LedgerEntry(seq: 3, kind: .item(.user("u3"), .append)),
            LedgerEntry(seq: 4, kind: .item(.user("u4"), .append)),
            LedgerEntry(seq: 5, kind: .coverList([1, 2, 3])),
            LedgerEntry(seq: 6, kind: .item(.user("检查点"), .replace(firstSeq: 1, lastSeq: 3))),
        ])
        #expect(log.compactedForModel() == [.user("检查点"), .user("u4")])
        #expect(log.items == [.user("u3"), .user("u4")])
    }

    @Test("清单全部不在账上:替换条目接在视图末尾")
    func allCoveredMissingAppendsAtEnd() throws {
        let log = try Conversation(entries: [
            LedgerEntry(seq: 7, kind: .item(.user("尾"), .append)),
            LedgerEntry(seq: 8, kind: .coverList([1, 2])),
            LedgerEntry(seq: 9, kind: .item(.user("检查点"), .replace(firstSeq: 1, lastSeq: 2))),
        ])
        #expect(log.compactedForModel() == [.user("尾"), .user("检查点")])
    }

    @Test("留底清单缺失或首尾与标记对不上:什么也不盖,宁可多留")
    func mismatchedCoverListCoversNothing() throws {
        let noList = try Conversation(entries: [
            LedgerEntry(seq: 1, kind: .item(.user("u1"), .append)),
            LedgerEntry(seq: 2, kind: .item(.user("u2"), .append)),
            LedgerEntry(seq: 3, kind: .item(.user("检查点"), .replace(firstSeq: 1, lastSeq: 2))),
        ])
        #expect(noList.compactedForModel() == [.user("u1"), .user("u2"), .user("检查点")])

        let mismatched = try Conversation(entries: [
            LedgerEntry(seq: 1, kind: .item(.user("u1"), .append)),
            LedgerEntry(seq: 2, kind: .item(.user("u2"), .append)),
            LedgerEntry(seq: 3, kind: .coverList([1, 2])),
            LedgerEntry(seq: 4, kind: .item(.user("检查点"), .replace(firstSeq: 2, lastSeq: 2))),
        ])
        // 标记只盖一条:按「标记即清单」盖 #2,不拿首尾对不上的留底
        #expect(mismatched.compactedForModel() == [.user("u1"), .user("检查点")])
    }

    @Test("观察规则作用在折叠之后:被盖掉的观察不算数,替换进来的观察算数")
    func observationRuleAfterFolding() {
        let log = Conversation(items: [obs("o1"), .user("u"), obs("o2")])
            .appendingReplacement(.user("检查点"), covering: [3])
        #expect(log.compactedForModel() == [obs("o1"), .user("u"), .user("检查点")])

        let replacedByObs = Conversation(items: [obs("o1"), .user("u")])
            .appendingReplacement(obs("o-short"), covering: [2])
        #expect(replacedByObs.compactedForModel() == [obs("o-short")])
    }

    @Test("appendReplacement:清单为空不入账;返回替换条目的序号")
    func appendReplacementReturnsSeq() {
        var log = Conversation(items: [.user("u1"), .user("u2")])
        #expect(log.appendReplacement(.user("x"), covering: []) == nil)
        #expect(log.entries.count == 2)
        #expect(log.appendReplacement(.user("检查点"), covering: [1, 2]) == 4)
        #expect(log.appendReplacement(.user("短版"), covering: [2]) == 5)
    }

    @Test("剥离图片保留序号与标记")
    func strippingImagesKeepsLedger() {
        let log = Conversation(items: [.user("u"), obs("带图", image: true)])
            .appendingReplacement(obs("短图", image: true), covering: [2])
        let stripped = log.strippingImages()
        #expect(stripped.entries.map(\.seq) == log.entries.map(\.seq))
        #expect(stripped.entries.last?.kind == .item(obs("短图"), .replace(firstSeq: 2, lastSeq: 2)))
    }
}
