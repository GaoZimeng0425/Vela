import Foundation
import Testing
@testable import AgentCore

/// 总账的折叠:旧段清理前后不变、账面问题不静默、随机对照(ADR-0024 4.8 第 2、8 条)。
@Suite("Conversation 总账·折叠", .timeLimit(.minutes(1)))
struct ConversationLedgerFoldTests {
    /// 模拟旧段清理:删掉序号小于 `below` 且已不在模型视图里的会话条目;替换条目被删时,
    /// 紧挨在它前面的留底清单一并删(两者同在一段,随段一起清理)。返回清理后的账。
    private func pruned(_ log: Conversation, below: Int = .max) throws -> Conversation {
        let visible = Set(LedgerFolding.model(log.entries).view.map(\.seq))
        let dropped = Set(log.entries.filter { entry in
            guard case .item = entry.kind, entry.seq < below else { return false }
            return !visible.contains(entry.seq)
        }.map(\.seq))
        return try Conversation(entries: log.entries.filter { entry in
            if case .compactionSummary = entry.kind { return !dropped.contains(entry.seq + 1) }
            return !dropped.contains(entry.seq)
        })
    }

    // MARK: - 被盖序号缺失

    @Test("被盖序号部分不在账上时跳过,其余照盖")
    func missingCoveredSeqsSkipped() throws {
        // 模拟 #1、#2 随旧段删掉:账从 #3 开始,检查点清单仍列着 1、2、3
        let log = try Conversation(entries: [
            LedgerEntry(seq: 3, kind: .item(.user("u3"), .append)),
            LedgerEntry(seq: 4, kind: .item(.user("u4"), .append)),
            LedgerEntry(seq: 5, kind: .compactionSummary(CompactionSummary(covered: [1, 2, 3]))),
            LedgerEntry(seq: 6, kind: .item(.user("检查点"), .replace(firstSeq: 1, lastSeq: 3, anchorSeq: 1, summarySeq: 5))),
        ])
        #expect(log.compactedForModel() == [.user("检查点"), .user("u4")])
        #expect(log.items == [.user("u3"), .user("u4")])
        #expect(log.foldIssues.isEmpty)
    }

    @Test("事件正文 #10 被短版 #50 盖、#11–#49 在后:删掉 #10 前后模型视图逐条相同")
    func prunedShortVersionKeepsPlace() throws {
        let log = try Conversation(items: (1...49).map { ConversationItem.user("u\($0)") })
            .appendingReplacement(.user("短版,完整见 #10"), covering: [10])
        let before = log.compactedForModel()
        #expect(before[9] == .user("短版,完整见 #10"))
        #expect(before[10] == .user("u11"))
        let after = try pruned(log)
        #expect(!after.entries.contains { $0.seq == 10 })
        #expect(after.compactedForModel() == before)
    }

    @Test("检查点盖住开头、保留尾部:删掉被盖的旧条目前后模型视图逐条相同")
    func prunedCheckpointKeepsPlace() throws {
        let log = try Conversation(items: (1...10).map { ConversationItem.user("u\($0)") })
            .appendingReplacement(.user("检查点一"), covering: Array(1...6))
            .appending(.user("u13"))
            .appendingReplacement(.user("检查点二"), covering: [12, 7, 8])
        let before = log.compactedForModel()
        #expect(before == [.user("检查点二"), .user("u9"), .user("u10"), .user("u13")])
        #expect(try pruned(log).compactedForModel() == before)
    }

    @Test("被盖条目只缺一部分:先拿掉被盖的再按锚点插回,落点与清理前相同")
    func partiallyPrunedKeepsPlace() throws {
        // u1,u2,u3;R 盖 [1,3] → [R, u2];删掉 #1(#3 还在)后仍是 [R, u2]
        let log = try Conversation(items: [.user("u1"), .user("u2"), .user("u3")])
            .appendingReplacement(.user("R"), covering: [1, 3])
        let before = log.compactedForModel()
        #expect(before == [.user("R"), .user("u2")])
        let after = try Conversation(entries: log.entries.filter { $0.seq != 1 })
        #expect(after.compactedForModel() == before)
        #expect(after.foldIssues.isEmpty)
    }

    @Test("盖已不在视图里的序号、或顺序与视图不一致:入账时抛错,账不变")
    func coverMustFollowView() throws {
        // u1,u2,u3;R4 盖 [1];R5 盖 [4] → 视图 [R5, u2, u3];#4 已被盖,不能再盖
        var log = try Conversation(items: [.user("u1"), .user("u2"), .user("u3")])
            .appendingReplacement(.user("R4"), covering: [1])
            .appendingReplacement(.user("R5"), covering: [4])
        let before = log
        #expect(throws: LedgerReplacementError.seqNotInView(4)) {
            try log.appendReplacement(.user("R7"), covering: [4, 3])
        }
        #expect(throws: LedgerReplacementError.seqNotInView(1)) {
            try log.appendReplacement(.user("R7"), covering: [1])
        }
        #expect(throws: LedgerReplacementError.coverOutOfViewOrder(2)) {
            try log.appendReplacement(.user("R7"), covering: [3, 2])
        }
        #expect(log == before)
        #expect(try log.appendReplacement(.user("R6"), covering: [5, 3]) == 7)
        #expect(log.entries.last?.kind == .item(.user("R6"), .replace(firstSeq: 5, lastSeq: 3, anchorSeq: 1, summarySeq: 6)))
    }

    @Test("清单全部不在账上:按锚点插回,不排到后面的条目之后")
    func allCoveredMissingUsesAnchor() throws {
        let log = try Conversation(entries: [
            LedgerEntry(seq: 7, kind: .item(.user("尾"), .append)),
            LedgerEntry(seq: 8, kind: .compactionSummary(CompactionSummary(covered: [1, 2]))),
            LedgerEntry(seq: 9, kind: .item(.user("检查点"), .replace(firstSeq: 1, lastSeq: 2, anchorSeq: 1, summarySeq: 8))),
            LedgerEntry(seq: 10, kind: .item(.user("新"), .append)),
        ])
        #expect(log.compactedForModel() == [.user("检查点"), .user("尾"), .user("新")])
    }

    @Test("锚点沿替换链传递:盖住一条替换条目时取它的锚点")
    func anchorFollowsReplacementChain() throws {
        // #6 盖 #2(锚点 2);#7 盖 #6 与 #3;删掉 #2、#3、#6 后 #7 仍落在 #1 之后、#4 之前
        let log = try Conversation(items: [.user("u1"), .user("u2"), .user("u3"), .user("u4"), .user("u5")])
            .appendingReplacement(.user("短二"), covering: [2])
            .appendingReplacement(.user("合并"), covering: [6, 3])
        let before = log.compactedForModel()
        #expect(before == [.user("u1"), .user("合并"), .user("u4"), .user("u5")])
        #expect(try pruned(log).compactedForModel() == before)
    }

    @Test("被删的替换条目再被盖:锚点取入账时记下的值,不按序号本身算")
    func anchorSurvivesPrunedReplacement() throws {
        // #50 盖 #10(锚点 10);#51 盖 [#50, #49](视图顺序)→ 落在原 #10 处、#11 之前
        let log = try Conversation(items: (1...49).map { ConversationItem.user("u\($0)") })
            .appendingReplacement(.user("短版"), covering: [10])
            .appendingReplacement(.user("合并"), covering: [50, 49])
        #expect(log.entries.last?.kind == .item(.user("合并"), .replace(firstSeq: 50, lastSeq: 49, anchorSeq: 10, summarySeq: 51)))
        let before = log.compactedForModel()
        #expect(before[9] == .user("合并"))
        #expect(before[10] == .user("u11"))
        let after = try pruned(log)
        #expect(!after.entries.contains { [10, 49, 50].contains($0.seq) })
        #expect(after.compactedForModel() == before)
    }

    // MARK: - 账面问题不静默

    @Test("清单缺失、首尾对不上:什么也不盖,并给出诊断")
    func inconsistentCoverListReported() throws {
        let noList = try Conversation(entries: [
            LedgerEntry(seq: 1, kind: .item(.user("u1"), .append)),
            LedgerEntry(seq: 2, kind: .item(.user("u2"), .append)),
            LedgerEntry(seq: 3, kind: .item(.user("检查点"), .replace(firstSeq: 1, lastSeq: 2, anchorSeq: 1))),
        ])
        #expect(noList.compactedForModel() == [.user("u1"), .user("u2"), .user("检查点")])
        #expect(noList.foldIssues == [.coverListMissing(replaceSeq: 3)])

        let mismatched = try Conversation(entries: [
            LedgerEntry(seq: 1, kind: .item(.user("u1"), .append)),
            LedgerEntry(seq: 2, kind: .item(.user("u2"), .append)),
            LedgerEntry(seq: 3, kind: .compactionSummary(CompactionSummary(covered: [1, 2]))),
            LedgerEntry(seq: 4, kind: .item(.user("检查点"), .replace(firstSeq: 2, lastSeq: 2, anchorSeq: 2, summarySeq: 3))),
        ])
        #expect(mismatched.compactedForModel() == [.user("u1"), .user("u2"), .user("检查点")])
        #expect(mismatched.foldIssues == [.coverListMismatch(replaceSeq: 4, coverList: [1, 2])])
    }

    @Test("引用的留底不在本条之前、或不是留底记录:记清单缺失,什么也不盖")
    func summaryReferenceMustPointBackToSummary() throws {
        let log = try Conversation(entries: [
            LedgerEntry(seq: 1, kind: .item(.user("u1"), .append)),
            LedgerEntry(seq: 2, kind: .item(.user("u2"), .append)),
            LedgerEntry(seq: 3, kind: .item(.user("检查点"), .replace(firstSeq: 1, lastSeq: 2, anchorSeq: 1, summarySeq: 2))),
        ])
        #expect(log.compactedForModel() == [.user("u1"), .user("u2"), .user("检查点")])
        #expect(log.foldIssues == [.coverListMissing(replaceSeq: 3)])
    }

    @Test("没有替换引用的留底(崩溃落在留底与检查点之间)不起作用,也不算账面问题")
    func orphanedSummaryIsInert() throws {
        let log = try Conversation(entries: [
            LedgerEntry(seq: 1, kind: .item(.user("u1"), .append)),
            LedgerEntry(seq: 2, kind: .compactionSummary(CompactionSummary(covered: [1]))),
            LedgerEntry(seq: 3, kind: .item(.user("u3"), .append)),
            LedgerEntry(seq: 4, kind: .compactionSummary(CompactionSummary(covered: [1]))),
        ])
        #expect(log.compactedForModel() == [.user("u1"), .user("u3")])
        #expect(log.foldIssues.isEmpty)
    }

    @Test("孤立留底后面紧跟一条只盖一条的替换:照常折叠,不被误配成首尾对不上")
    func orphanedSummaryNotMisattributed() throws {
        // 崩溃留下 #3 留底[1,2](检查点没写成);重启后 #4 是瘦身短版,只盖 #2——按「紧挨」认会被误配
        let log = try Conversation(entries: [
            LedgerEntry(seq: 1, kind: .item(.user("u1"), .append)),
            LedgerEntry(seq: 2, kind: .item(.user("u2"), .append)),
            LedgerEntry(seq: 3, kind: .compactionSummary(CompactionSummary(covered: [1, 2]))),
            LedgerEntry(seq: 4, kind: .item(.user("短版"), .replace(firstSeq: 2, lastSeq: 2, anchorSeq: 2))),
        ])
        #expect(log.compactedForModel() == [.user("u1"), .user("短版")])
        #expect(log.foldIssues.isEmpty)
    }

    @Test("锚点晚于本条序号或小于 1:记账面问题,什么也不盖,以本条序号为锚点接在末尾")
    func anchorAfterEntryReported() throws {
        let log = try Conversation(entries: [
            LedgerEntry(seq: 1, kind: .item(.user("u1"), .append)),
            LedgerEntry(seq: 2, kind: .item(.user("u2"), .append)),
            LedgerEntry(seq: 3, kind: .item(.user("短版"), .replace(firstSeq: 1, lastSeq: 1, anchorSeq: 9))),
            LedgerEntry(seq: 4, kind: .item(.user("u4"), .append)),
        ])
        #expect(log.compactedForModel() == [.user("u1"), .user("u2"), .user("短版"), .user("u4")])
        #expect(log.foldIssues == [.anchorAfterEntry(replaceSeq: 3, anchorSeq: 9)])

        let nonPositive = try Conversation(entries: [
            LedgerEntry(seq: 1, kind: .item(.user("u1"), .append)),
            LedgerEntry(seq: 2, kind: .item(.user("短版"), .replace(firstSeq: 1, lastSeq: 1, anchorSeq: 0))),
            LedgerEntry(seq: 3, kind: .item(.user("u3"), .append)),
        ])
        #expect(nonPositive.compactedForModel() == [.user("u1"), .user("短版"), .user("u3")])
        #expect(nonPositive.foldIssues == [.anchorNotPositive(replaceSeq: 2, anchorSeq: 0)])
    }

    // MARK: - 随机对照(固定种子)

    /// SplitMix64:固定种子,结果可复现。
    private struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private func randomItem(_ n: Int, using rng: inout SeededGenerator) -> ConversationItem {
        switch Int.random(in: 0..<4, using: &rng) {
        case 0: .user("u\(n)")
        case 1: .observation(Observation(text: "o\(n)"))
        case 2: .assistant(AssistantMessage(text: "a\(n)", calls: [ToolCall(id: "c\(n)", name: "k", args: [:])]))
        default: .toolResult(callID: "c\(n)", name: "k", result: .success("r\(n)"))
        }
    }

    @Test("随机对照:300 组只有 append 的账,模型投影与旧 compactedForModel 逐字相同")
    func randomAppendOnlyMatchesLegacy() {
        var rng = SeededGenerator(state: 20_261_212)
        for _ in 0..<300 {
            let items = (0..<Int.random(in: 0...40, using: &rng)).map { randomItem($0, using: &rng) }
            let keep = Int.random(in: 0...3, using: &rng)
            #expect(Conversation(items: items).compactedForModel(keepingLatestObservations: keep)
                    == legacyCompacted(items, keep: keep))
        }
    }

    @Test("随机对照:300 本带替换的账,全部清理与只清一段前缀,前后模型视图都逐条相同,且无账面问题")
    func randomPruneKeepsModelView() throws {
        var rng = SeededGenerator(state: 42)
        for _ in 0..<300 {
            var log = Conversation()
            for n in 0..<Int.random(in: 1...40, using: &rng) {
                let view = LedgerFolding.model(log.entries).view.map(\.seq)
                if !view.isEmpty, Int.random(in: 0..<4, using: &rng) == 0 {
                    try appendRandomReplacement(&log, view: view, n: n, using: &rng)
                } else {
                    log.append(randomItem(n, using: &rng))
                }
            }
            let expected = log.compactedForModel()
            let cut = Int.random(in: 1...log.nextSeq, using: &rng)
            #expect(log.foldIssues.isEmpty)
            #expect(try pruned(log).compactedForModel() == expected, "\(describeFold(log))")
            #expect(try pruned(log, below: cut).compactedForModel() == expected, "前缀 <\(cut) \(describeFold(log))")
            #expect(try pruned(log, below: cut).foldIssues.isEmpty)
            // 内存里只留视图下界起的那段:模型视图与投影逐条相同
            if let floor = log.viewFloorSeq {
                let dropped = log.droppingEntries(before: floor)
                #expect(dropped.modelViewSeqs == log.modelViewSeqs, "下界 \(floor) \(describeFold(log))")
                #expect(dropped.compactedForModel() == expected)
                #expect(dropped.foldIssues.isEmpty)
            }
        }
    }

    @Test("随机对照:300 本带替换的账,批量单条替换与逐条 appendReplacement 折出的视图逐条相同、账面相同")
    func randomBatchMatchesSequential() throws {
        var rng = SeededGenerator(state: 2_026_1213)
        for _ in 0..<300 {
            var log = Conversation()
            for n in 0..<Int.random(in: 1...40, using: &rng) {
                let view = LedgerFolding.model(log.entries).view.map(\.seq)
                if !view.isEmpty, Int.random(in: 0..<4, using: &rng) == 0 {
                    try appendRandomReplacement(&log, view: view, n: n, using: &rng)
                } else {
                    log.append(randomItem(n, using: &rng))
                }
            }
            // 视图里随机挑一组(按视图顺序),各配一条短版
            let picks = LedgerFolding.model(log.entries).view.map(\.seq).filter { _ in Bool.random(using: &rng) }
            let replacements = picks.map { (covered: $0, item: ConversationItem.user("短\($0)")) }
            var sequential = log
            for (seq, item) in replacements { try sequential.appendReplacement(item, covering: [seq]) }
            let batched = try log.appendingSingleReplacements(replacements)
            #expect(batched == sequential, "\(describeFold(log))")
            #expect(batched.compactedForModel() == sequential.compactedForModel())
            #expect(batched.foldIssues.isEmpty)
        }
    }

    /// 按视图顺序取一段子集(可不连续)入账;顺带随机试一次盖已被盖的序号,应抛错且账不变。
    private func appendRandomReplacement(
        _ log: inout Conversation, view: [Int], n: Int, using rng: inout SeededGenerator
    ) throws {
        let hidden = Set(log.entries.compactMap { entry -> Int? in
            guard case .item = entry.kind else { return nil }
            return entry.seq
        }).subtracting(view)
        if let stale = hidden.randomElement(using: &rng) {
            let before = log
            let attempt = (view.filter { _ in Bool.random(using: &rng) } + [stale])
            #expect(throws: LedgerReplacementError.seqNotInView(stale)) {
                try log.appendReplacement(.user("坏"), covering: attempt)
            }
            #expect(log == before)
        }
        let covered = view.filter { _ in Bool.random(using: &rng) }
        try log.appendReplacement(.user("r\(n)"), covering: covered.isEmpty ? [view[0]] : covered)
    }

    /// 失败时打印两边的视图(序号@锚点)与替换标记,便于复现。
    private func describeFold(_ log: Conversation) -> String {
        let v = LedgerFolding.model(log.entries).view.map { "\($0.seq)@\($0.anchor)" }.joined(separator: " ")
        let p = (try? pruned(log)).map { LedgerFolding.model($0.entries).view.map { "\($0.seq)@\($0.anchor)" }.joined(separator: " ") } ?? ""
        let marks = log.entries.compactMap { e -> String? in
            switch e.kind {
            case .compactionSummary(let s): return "#\(e.seq)L\(s.covered)"
            case .item(_, .replace(_, _, let a, _)): return "#\(e.seq)R@\(a)"
            default: return nil
            }
        }.joined(separator: " ")
        return "ORIG[\(v)] PRUNED[\(p)] MARKS[\(marks)]"
    }
}
