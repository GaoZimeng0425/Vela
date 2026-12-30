import AgentCore
import Foundation
import Testing
import TestTempRoot
import TestWaits
@testable import Session
@testable import SessionCore

/// 消息下面的时间:怎么写、每一行的时刻从哪来、哪些行不带、旧缓存打开后从日志重折
@MainActor
@Suite("消息时间", .timeLimit(.minutes(5)))
struct MessageTimeTests {
    typealias AssistantMessage = AgentCore.AssistantMessage

    private let shanghai = TimeZone(secondsFromGMT: 8 * 3600)!

    private func at(_ text: String) throws -> Date { try Date(text, strategy: .iso8601) }

    // MARK: - 写法

    @Test("今天只写几点,昨天写「昨天」,今年更早写月日,往年连年份一起写;24 小时制,日子照给的时区算", arguments: [
        ("2026-12-24T06:32:00Z", "14:32"),
        ("2026-12-23T16:05:00Z", "00:05"), // 当地已经是 24 日零点五分
        ("2026-12-23T15:59:00Z", "昨天 23:59"),
        ("2026-12-22T06:32:00Z", "12月22日 14:32"),
        ("2026-01-05T01:07:00Z", "1月5日 09:07"),
        ("2025-12-22T06:32:00Z", "2025年12月22日 14:32"),
    ])
    func label(time: String, written: String) throws {
        #expect(MessageTime.label(try at(time), now: try at("2026-12-24T12:00:00Z"), timeZone: shanghai) == written)
    }

    @Test("跨过零点,同一条从「今天」变成「昨天」;元旦看前一天的也是「昨天」,再过一天连年份一起写")
    func acrossMidnight() throws {
        let said = try at("2026-12-31T15:50:00Z") // 当地 31 日 23:50
        func label(_ now: String) throws -> String { MessageTime.label(said, now: try at(now), timeZone: shanghai) }
        #expect(try label("2026-12-31T15:59:59Z") == "23:50")
        #expect(try label("2026-12-31T16:00:00Z") == "昨天 23:50")
        #expect(try label("2027-01-01T16:00:00Z") == "2026年12月31日 23:50")
    }

    @Test("不随「今天」变的写法(「已切回 … 的对话」与旧对话列表)写月日与几点")
    func stamp() throws {
        #expect(MessageTime.stamp(try at("2026-12-15T06:30:00Z"), timeZone: shanghai) == "12月15日 14:30")
    }

    // MARK: - 时刻从哪来

    /// 从头折一遍,各种事件的时刻由测试定:收下是第 1 秒,读走入账是第 2 秒,回复写完是第 3 秒,别的是第 9 秒
    private func fold(_ script: ChatScript, received: Int64 = 1000) throws -> ChatState {
        try script.session.snapshotEvents().reduce(ChatState()) { state, event in
            let time: Int64 = switch event.data {
            case .agentInboxSpliced: received
            case .userMessage: 2000
            case .assistantMessage: 3000
            default: 9000
            }
            return try ChatProjection().apply(state, event: SessionEvent(seq: event.seq, time: time, data: event.data, ignorable: event.ignorable,
                                                                         surfaceOp: event.surfaceOp, sourceEventSeqs: event.sourceEventSeqs))
        }
    }

    private func said(_ id: String, _ text: String) -> String { "〔语音 · \(id)〕\n用户说:「\(text)」" }

    @Test("用户的话记收下的时刻,读走入账不改;回复记写完那条事件的时刻;没经收件口的记它自己的")
    func rowsRememberTheirEvent() throws {
        var script = try ChatScript()
        try script.receive(id: "e1", text: said("e1", "整理桌面"))
        try script.startTurn()
        try script.record(id: "e1", text: said("e1", "整理桌面"))
        try script.reply(AssistantMessage(text: "整理好了"))
        try script.say(said("e2", "再看一眼"))
        let state = try fold(script)
        #expect(state.rows.map(\.kind) == [.user("整理桌面", .voice), .assistant("整理好了"), .user("再看一眼", .voice)])
        #expect(state.rows.map(\.time) == [1000, 3000, 2000])
    }

    @Test("时刻读不到(不是正数)就不记,不编一个")
    func unreadableTime() throws {
        var script = try ChatScript()
        try script.receive(id: "e1", text: said("e1", "整理桌面"))
        #expect(try fold(script, received: 0).rows.map(\.time) == [nil])
        #expect(try fold(script, received: 7).rows.map(\.time) == [7])
    }

    // MARK: - 列表上

    private func followed(_ script: ChatScript, now: @escaping @MainActor () -> Date = { Date() }) throws -> ChatFeed {
        let feed = ChatFeed(now: now)
        try feed.follow(script.session, chat: script.chatHandle, inbox: script.inboxHandle, registry: script.registry)
        return feed
    }

    private func time(of event: SessionEvent?) throws -> Date { Date(timeIntervalSince1970: Double(try #require(event).time) / 1000) }

    @Test("用户的话、来源标签、回复带时刻;工具、任务卡、提示不带")
    func whichRowsCarryTime() throws {
        var script = try ChatScript()
        try script.receive(id: "e1", text: said("e1", "整理桌面"))
        let received = try time(of: script.session.snapshotEvents().last)
        try script.receive(id: "s1", text: EventInputLabel.render(source: .schedule, title: "每天 9 点", body: "看日程"))
        try script.reply(AssistantMessage(text: "先看看", calls: [ToolCall(id: "c1", name: "look", args: [:]),
                                                               ToolCall(id: "c2", name: TaskDispatchReceipt.toolName, args: [:])]))
        let replied = try time(of: script.session.snapshotEvents().last)
        try script.result(callID: "c2", TaskDispatchReceipt.render(taskID: "t-1", kind: "desktop"))
        let feed = try followed(script)
        feed.addNotice("已打断")
        #expect(feed.messages.map { $0.time != nil } == [true, true, true, false, false, false], "\(feed.messages)")
        #expect(feed.messages[0].time == received)
        #expect(feed.messages[2].time == replied)
        #expect(feed.messages[4].kind == .task(taskID: "t-1"))
    }

    @Test("界面自己先放上去的话用放上去那一刻,换成正式的一行时刻照样在;正在写的回复还没有时刻,写完才有")
    func localRows() async throws {
        var script = try ChatScript()
        let shown = try at("2026-12-24T06:32:00Z")
        let feed = try followed(script) { shown }
        feed.addUnsentInput(id: "u1", text: "整理桌面", source: .voice)
        #expect(feed.messages.map(\.time) == [shown])
        feed.removeUnsentInput(id: "u1")
        try script.receive(id: "e1", text: said("e1", "整理桌面"))
        #expect(await feedSettled { feed.messages.map(\.kind) == [.user("整理桌面", .voice)] })
        #expect(feed.messages.map(\.time) == [try time(of: script.session.snapshotEvents().last)])
        feed.turnBegan()
        feed.handle(TextDelta("整理"))
        #expect(feed.messages.last?.kind == .assistant("整理") && feed.messages.last?.time == nil)
        try script.reply(AssistantMessage(text: "整理好了"))
        #expect(await feedSettled { feed.messages.last?.kind == .assistant("整理好了") })
        #expect(feed.messages.last?.time == (try time(of: script.session.snapshotEvents().last)))
    }

    @Test("没进主 Agent 就被丢下的输入(上次进程留下的):写那条事件的时刻,不是现在;读不到的不写")
    func discardedInputKeepsItsTime() throws {
        let feed = ChatFeed()
        let said = try at("2026-12-23T01:00:00Z")
        feed.addUnprocessedInput(text: "每天 9 点", source: .schedule, recordedAt: said.timeIntervalSince1970)
        feed.addUnprocessedInput(text: "在吗", source: .text, recordedAt: said.timeIntervalSince1970)
        feed.addUnprocessedInput(text: "更早的", source: .webhook, recordedAt: 0)
        #expect(feed.messages.map(\.time) == [said, said, nil])
    }

    // MARK: - 旧缓存

    /// 缓存文档改成某一版折出来的样子:行里没有时刻,正文换成一句认得出是缓存里来的
    private func rewriteCache(_ root: URL, _ id: String, version: Int) throws {
        let file = root.appendingPathComponent("session_projcache/sessions/\(id).json")
        func object(_ value: Any?) throws -> [String: Any] { try #require(value as? [String: Any]) }
        var document = try object(JSONSerialization.jsonObject(with: Data(contentsOf: file)))
        var record = try object(document["record"]), rows = try object(record["rows"])
        var chat = try object(rows["chat"]), state = try object(chat["val"])
        state["rows"] = try #require(state["rows"] as? [[String: Any]]).map { row in
            var old = row
            old["time"] = nil
            old["kind"] = ["assistant": ["_0": "缓存里的字"]]
            return old
        }
        chat["val"] = state
        chat["ver"] = version
        rows["chat"] = chat
        record["rows"] = rows
        document["record"] = record
        try JSONSerialization.data(withJSONObject: document).write(to: file)
    }

    @Test("上一版的缓存不再读,从日志重折,旧消息有时间;对照:版本对得上的照读", arguments: [true, false])
    func oldCacheIsRefolded(isOld: Bool) async throws {
        let (sessions, root) = try tempSessions("message-time")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try sessions.create(kind: AgentSessions.dialogueKind)
        let text = said("e1", "整理桌面")
        try session.append(.userMessage(UserMessage(id: "e1", content: [.text(TextBlock(text: text))], source: .user)), surfaceOp: .append)
        let saidAt = try time(of: session.snapshotEvents().last)
        // 旧缓存摆在另一个目录里。在原目录里改不行:会话放下之后,缓存还在后台再写一次,会把改好的那份盖回去。
        // 往新目录写的这份缓存挂在一个空的登记处上,没有会话会触发它的后台写
        let aged = TestTempRoot.url.appendingPathComponent("vela-message-time-aged-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: aged) }
        try await SessionProjectionCache(registry: sessions.registry, store: SessionStore(), root: aged).write(session)
        await sessions.retire(session)
        try FileManager.default.copyItem(at: root.appendingPathComponent("\(session.id).jsonl"), to: aged.appendingPathComponent("\(session.id).jsonl"))
        try rewriteCache(aged, session.id, version: isOld ? 3 : ChatProjection.stateVersion)

        let reborn = try AgentSessions(root: aged) { _ in }
        let cached = try #require(reborn.cache).cachedSnapshot(session.header, keys: [ChatProjection.key])?.values[ChatProjection.key]
        #expect((cached == nil) == isOld)
        #expect((cached?.encoded().contains("缓存里的字") ?? false) == !isOld)
        let feed = ChatFeed()
        try feed.follow(try await reborn.open(session.id), chat: reborn.chatHandle, inbox: reborn.inboxHandle, registry: reborn.registry)
        #expect(feed.messages.map(\.kind) == [.user("整理桌面", .voice)])
        #expect(feed.messages.map(\.time) == [saidAt])
    }
}
