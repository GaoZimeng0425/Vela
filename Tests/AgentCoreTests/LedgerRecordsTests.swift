import Foundation
import Testing
@testable import AgentCore

/// 账上的压缩记录、请求配置与请求戳;按账复原历史请求(ADR-0024 4.8 第 6、9 条)。
@Suite("总账·记录与请求复原", .timeLimit(.minutes(1)))
struct LedgerRecordsTests {
    private let spec = ToolSpec(name: "click", description: "点", parameters: [ToolParam(type: "string", name: "ref", description: "元素")])

    private func ledgerWithReply() -> Conversation {
        var log = Conversation(items: [.user("u1"), .observation(Observation(text: "o2"))])
        let request = log.appendUnchecked(.request(RequestConfig(system: "sys", tools: [spec], model: "glm")))
        log.appendUnchecked(.item(.assistant(AssistantMessage(text: "好")), .append),
                         requestStamp: RequestStamp(requestSeq: request, sentSeqs: [1, 2], runtimeContext: "<vela:ctx>x</vela:ctx>"))
        return log
    }

    @Test("各类记录与请求戳编解码往返不变")
    func codableRoundTrip() throws {
        var log = ledgerWithReply()
        log.appendUnchecked(.compactionStart(CompactionStart(reason: .contextOverflow)))
        try log.appendReplacement(.user("检查点"), covering: [1, 2],
                                  summary: SummaryProvenance(tokensBefore: 99, model: "m", draft: "稿"))
        log.appendUnchecked(.compactionEnd(CompactionEnd(failure: nil)))
        log.appendUnchecked(.compactionEnd(CompactionEnd(failure: "输出为空")))
        let decoded = try JSONDecoder().decode(Conversation.self, from: JSONEncoder().encode(log))
        #expect(decoded == log)
    }

    @Test("盖多条:留底带上摘要来历,清单以实际被盖序号为准;压缩记录与请求配置不进两个投影")
    func summaryCarriesProvenance() throws {
        var log = ledgerWithReply()
        let start = log.appendUnchecked(.compactionStart(CompactionStart(reason: .stepBoundary)))
        let checkpoint = try log.appendReplacement(.user("检查点"), covering: [1, 2, 4],
                                                   summary: SummaryProvenance(tokensBefore: 10, model: "m", draft: "稿"))
        log.appendUnchecked(.compactionEnd(CompactionEnd()))
        #expect(log.entry(at: start + 1)?.kind
                == .compactionSummary(CompactionSummary(covered: [1, 2, 4], tokensBefore: 10, model: "m", draft: "稿")))
        #expect(log.entry(at: checkpoint)?.kind
                == .item(.user("检查点"), .replace(firstSeq: 1, lastSeq: 4, anchorSeq: 1, summarySeq: start + 1)))
        #expect(log.compactedForModel() == [.user("检查点")])
        #expect(log.items == [.user("u1"), .observation(Observation(text: "o2")), .assistant(AssistantMessage(text: "好"))])
        #expect(log.foldIssues.isEmpty)
    }

    @Test("按账复原:配置按序号、条目按序号清单、状态块取请求戳原文")
    func restoresRequest() throws {
        let log = ledgerWithReply()
        #expect(try log.restoredRequest(forReplySeq: 4) == ModelRequest(
            system: "sys", items: [.user("u1"), .observation(Observation(text: "o2"))], tools: [spec],
            runtimeContext: "<vela:ctx>x</vela:ctx>"))
    }

    @Test("复原失败如实报原因:不是回复、没有请求戳、配置或条目已不在账上")
    func restoreFailures() throws {
        let log = ledgerWithReply()
        #expect(throws: RequestRestoreError.replyNotFound(1)) { try log.restoredRequest(forReplySeq: 1) }
        #expect(throws: RequestRestoreError.replyNotFound(9)) { try log.restoredRequest(forReplySeq: 9) }
        let unstamped = log.appending(.assistant(AssistantMessage(text: "旧")))
        #expect(throws: RequestRestoreError.stampMissing(replySeq: 5)) { try unstamped.restoredRequest(forReplySeq: 5) }
        let noRequest = try Conversation(entries: log.entries.filter { $0.seq != 3 })
        #expect(throws: RequestRestoreError.requestMissing(requestSeq: 3)) { try noRequest.restoredRequest(forReplySeq: 4) }
        let noItem = try Conversation(entries: log.entries.filter { $0.seq != 1 })
        #expect(throws: RequestRestoreError.itemMissing(seq: 1)) { try noItem.restoredRequest(forReplySeq: 4) }
    }

    @Test("剥离截图不丢请求戳")
    func strippingKeepsStamp() {
        let log = ledgerWithReply()
        #expect(log.strippingImages().entries.last?.requestStamp == log.entries.last?.requestStamp)
    }

    @Test("挂钩加的不常变的话与控制项(ADR-0028):没有时不写字段,与早先的记录同一个样子;早先的记录照样读回")
    func hookFieldsCodable() throws {
        let plain = RequestConfig(system: "sys", tools: [spec], model: "glm", memoryCatalog: "目录")
        let json = try String(decoding: JSONEncoder().encode(plain), as: UTF8.self)
        #expect(!json.contains("steadyTail"))
        #expect(!json.contains("controls"))
        let legacy = Data(#"{"system":"sys","tools":[],"model":"glm","memoryCatalog":"目录"}"#.utf8)
        #expect(try JSONDecoder().decode(RequestConfig.self, from: legacy).steadyTail == nil)
        let full = RequestConfig(system: "sys", tools: [spec], model: "glm", memoryCatalog: "目录", steadyTail: "不常变的话",
                                 controls: RequestControls(maxOutputTokens: 4096))
        #expect(try JSONDecoder().decode(RequestConfig.self, from: JSONEncoder().encode(full)) == full)
        // 一项都没动的控制项等于没有
        #expect(RequestConfig(system: "sys", tools: [], model: nil, controls: RequestControls()).controls == nil)
    }

    @Test("挂钩追加的条目带着「哪个挂钩加的」(ADR-0028):没有时不写字段;早先的记录照样读回")
    func hookMarkCodable() throws {
        let plain = LedgerEntry(seq: 1, kind: .item(.user("任务"), .append))
        #expect(try !String(decoding: JSONEncoder().encode(plain), as: UTF8.self).contains("hook"))
        let legacy = Data(#"{"kind":{"item":{"_0":{"user":{"_0":"任务"}},"_1":{"append":{}}}},"seq":1}"#.utf8)
        #expect(try JSONDecoder().decode(LedgerEntry.self, from: legacy) == plain)
        let added = LedgerEntry(seq: 2, kind: .item(.user("跟着说的"), .append), hook: "跟着说")
        #expect(try JSONDecoder().decode(LedgerEntry.self, from: JSONEncoder().encode(added)) == added)
    }
}
