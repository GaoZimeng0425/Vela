import Foundation
import Memory
import TaskBoard
import Testing
@testable import EventCore
@testable import Vela

/// 事件库落盘抹密钥的接线与端到端(ADR-0023 第 11 节):装配根建 `EventStore` 时传 `SecretRedactor.redact`
/// (与记忆、会话记录同一套规则)。机制(逐叶子、键名不动、nil 不抹)在 EventCoreTests 用本地闭包验过,
/// 这里用真抹除器验:占位符进库、无密钥逐字不变、看板重建照常。
@Suite("EventStoreSecretRedaction", .timeLimit(.minutes(2)))
struct EventStoreSecretRedactionTests {
    private func tempStore(redacted: Bool) throws -> EventStore {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-event-redaction-\(UUID().uuidString).sqlite")
        return try EventStore(url: url, textRedactor: redacted ? SecretRedactor.redact : nil)
    }

    /// 事件只建一次、时刻写死:读回的对比不含墙钟
    private func append(_ store: EventStore, _ event: SourceEvent) throws -> SubscriberEvent {
        try #require(try store.append(event, source: "timer", hops: 0, rootSeq: nil, recordedAt: 10, targets: []))
    }

    @Test("真密钥落库成占位符:读回接口是占位符,盖章返回值是原值")
    func realSecretBecomesPlaceholder() throws {
        let store = try tempStore(redacted: true)
        let secret = "配置里 sk-abcdefghijklmnopqrstuv 已换"
        let event = SourceEvent(id: "s1", type: "test.tick", summary: secret,
                                body: .object(["note": .string("password=Hunter22abc")]))
        let stamped = try append(store, event)
        #expect(stamped.summary == secret)  // 内存里(盖章返回值)是原值
        let read = try #require(try store.events(in: stamped.seq...stamped.seq).events.first)
        #expect(read.summary.contains(SecretRedactor.placeholder))
        #expect(!read.summary.contains("sk-"))
        guard case .object(let fields) = read.body, case .string(let note)? = fields["note"] else {
            Issue.record("body 形状变了:\(read.body)")
            return
        }
        #expect(note.contains(SecretRedactor.placeholder))
        #expect(!note.contains("Hunter22abc"))
    }

    @Test("没有密钥:接与不接抹除器读回逐字相同;多字节中文与 emoji 不被切坏")
    func passthroughIdentical() throws {
        let with = try tempStore(redacted: true)
        let without = try tempStore(redacted: false)
        let event = SourceEvent(id: "p1", type: "test.tick",
                                summary: "汉语句子 🎙️ 与 emoji,数字 12345,普通 token 一词",
                                body: .object(["note": .string("中文 🎵 文本"), "token": .string("abc"),
                                               "deep": .array([.string("层 🌙")])]))
        _ = try append(with, event)
        _ = try append(without, event)
        let fromRedacting = try with.events(in: 1...1).events
        let fromPlain = try without.events(in: 1...1).events
        #expect(fromRedacting == fromPlain)
    }

    /// 一件带密钥的任务:派活 → 开工 → 完成(结论里带密钥)
    @MainActor
    @Test("任务看板重建:带密钥的结论落库成占位符,卡上显示占位符、状态与序号照常")
    func boardRebuildShowsPlaceholder() async throws {
        let store = try tempStore(redacted: true)
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        let board = TaskLedger(appSource: BuiltinRoutes.appSource)
        let signal = ChangeSignal()
        signal.watch(board)
        await TaskBoardStartup.run(hub: hub, board: board, onProblem: { _ in })
        let conclusion = "搞定,新密码是 Hunter22abc"
        await hub.receive(SourceEvent(id: "t1-d", type: "task.desktop", subject: "t1",
                                      body: .object(["instruction": .string("打开备忘录,记下 password=Hunter22abc")])), from: "main")
        await hub.receive(SourceEvent(id: "t1-p", type: "task.progress", subject: "t1",
                                      body: .object(["phase": .string("start")])), from: "desktop")
        await hub.receive(SourceEvent(id: "t1-c", type: "task.completed", subject: "t1",
                                      body: .object(["conclusion": .string(conclusion)])), from: "desktop")
        try await signal.until { board.card(taskID: "t1")?.column == .completed }
        let card = try #require(board.card(taskID: "t1"))
        #expect(card.column == .completed)
        #expect(card.handlings.map(\.seq) == [1, 2, 3])  // 序号照常:三条事件按先后记经手
        #expect(card.instruction.contains(SecretRedactor.placeholder))
        #expect(!card.instruction.contains("Hunter22abc"))
        #expect(card.conclusion?.contains(SecretRedactor.placeholder) == true)
        #expect(card.conclusion?.contains("Hunter22abc") == false)
        // 库里那份与卡上一致:序号、结论
        let logged = try store.events(ofType: "task.*").events.filter { $0.subject == "t1" }
        #expect(logged.map(\.seq) == [1, 2, 3])
        guard case .object(let fields) = (logged.last?.body ?? .null), case .string(let stored)? = fields["conclusion"] else {
            Issue.record("结果事件不在库里或形状变了")
            return
        }
        #expect(stored.contains(SecretRedactor.placeholder))
        #expect(!stored.contains("Hunter22abc"))
    }
}
