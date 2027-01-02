import Foundation
import Testing
import TestTempRoot
import TestWaits
@testable import SessionCore

// 落盘抹密钥(ADR-0033 第 12 节)的持久化层测试。抹除器以闭包注入(装配根接 Memory 的 SecretRedactor.redact),
// 这里用替换固定样例的假函数钉住合同:盘上是替换后的、内存里的日志还是原文、读回来是抹过的、
// 活跃路由与投影缓存两条写盘路都过、没有密钥的记录逐字节不变、每条事件只多一遍线性抹除。

@Suite("会话记录落盘抹密钥", .timeLimit(.minutes(5)))
struct SessionPersistenceRedactionTests {
    private static let secret = "Sup3rS3cret!"
    private static let mark = "[已抹]"
    /// 假抹除器:与 SecretRedactor 同形的替换(占位符不同,不依赖 Memory 模块)
    private static let fakeRedactor: @Sendable (String) -> String = { text in
        text.replacingOccurrences(of: secret, with: mark)
    }

    // MARK: 测试台

    private func makeRoot() -> URL {
        TestTempRoot.url
            .appendingPathComponent("vela-session-redaction-\(UUID().uuidString)", isDirectory: true)
    }

    private func makeBackend(_ root: URL,
                             redactor: (@Sendable (String) -> String)? = nil,
                             scheduler: (any SessionWriteWindowScheduler)? = nil) throws -> JSONLSessionPersistence {
        var options = JSONLSessionPersistenceOptions()
        options.textRedactor = redactor
        if let scheduler { options.windowScheduler = scheduler }
        return try JSONLSessionPersistence(root: root, options: options)
    }

    private func makeStack(_ root: URL, redactor: (@Sendable (String) -> String)? = nil) throws -> (SessionStore, SessionPersistenceBinding) {
        let backend = try makeBackend(root, redactor: redactor)
        let store = SessionStore()
        return (store, SessionPersistenceBinding(store: store, persistence: backend))
    }

    private func logFile(_ root: URL, _ id: String) throws -> String {
        String(decoding: try Data(contentsOf: root.appendingPathComponent("\(id).jsonl")), as: UTF8.self)
    }

    /// 用户/助手/工具结果的正文(文本块拼起来)
    private static func textContent(_ blocks: [ContentBlock]) -> String {
        blocks.compactMap { if case .text(let block) = $0 { return block.text } else { return nil } }.joined()
    }

    private func messageTexts(_ events: [SessionEvent]) -> [String] {
        events.compactMap { event in
            switch event.data {
            case .userMessage(let message): return Self.textContent(message.content)
            case .assistantMessage(let data): return Self.textContent(data.message.content)
            case .toolResult(let data): return Self.textContent(data.message.content)
            default: return nil
            }
        }
    }

    private func streamChunkTexts(_ events: [SessionEvent]) -> [String] {
        var out: [String] = []
        for event in events {
            let records: [AssistantStreamRecord]
            if case .assistantMessage(let data) = event.data { records = data.stream }
            else if case .assistantAttempt(let data) = event.data { records = data.stream }
            else { continue }
            for record in records {
                if case .textChunks(let run) = record { out += run.texts }
                if case .reasoningChunks(let run) = record { out += run.texts }
            }
        }
        return out
    }

    /// 自有记录载荷里某个键的字符串值
    private func pluginText(_ events: [SessionEvent], type: String, key: String) -> String? {
        for event in events {
            if case .plugin(let record) = event.data, record.type == type,
               case .object(let fields) = record.data, case .string(let text) = fields[key] {
                return text
            }
        }
        return nil
    }

    /// 自有记录载荷里某个键的字符串数组元素
    private func pluginArrayTexts(_ events: [SessionEvent], type: String, key: String) -> [String] {
        for event in events {
            if case .plugin(let record) = event.data, record.type == type,
               case .object(let fields) = record.data, case .array(let items) = fields[key] {
                return items.compactMap { if case .string(let text) = $0 { return text } else { return nil } }
            }
        }
        return []
    }

    private func firstToolCall(_ events: [SessionEvent]) -> ToolCallData? {
        for event in events {
            if case .toolCall(let data) = event.data { return data }
        }
        return nil
    }

    // MARK: JSONL 行

    @Test("带密钥的事件:盘上是占位符,内存里的日志还是原文,读回来是抹过的")
    func redactsDiskKeepsMemoryAndReadBack() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, binding) = try makeStack(root, redactor: Self.fakeRedactor)
        let session = try store.create("r")
        try appendUser(session, text: "口令 \(Self.secret) 收好")
        try session.append(.toolCall(ToolCallData(turn: 0, step: 0, callId: "c1", name: "mcp__search__query",
                                                  arguments: "{\"query\":\"\(Self.secret)\"}")))
        try session.append(.toolResult(ToolResultData(turn: 0, step: 0,
                                                      message: makeToolResult("c1", "查询输出 \(Self.secret)", isError: true),
                                                      error: ToolResultError(name: "run_script", code: "boom",
                                                                             reason: "命令 \(Self.secret) 跑挂了"),
                                                      // 工具卡(ADR-0069)里的字也抹
                                                      meta: .object(["card": .object([
                                                          "title": .string(Self.secret),
                                                          "rows": .array([.object(["note": .string(Self.secret)])]),
                                                      ])]))),
                           surfaceOp: .append)
        try session.append(.assistantMessage(AssistantMessageData(
            turn: 0, step: 0, message: makeAssistant("回复提到 \(Self.secret)"),
            stream: [.textChunks(AssistantTextChunkRun(time0: 1, index: 0, dt: [4], texts: ["回复提到 ", Self.secret]))])),
        surfaceOp: .append)
        try session.append(.plugin(PluginRecord(type: "vela/observation", data: .object([
            "text": .string("屏幕上写着 \(Self.secret)"), "capturedAt": .number(1), "ms": .number(2)]))))
        try session.append(.plugin(PluginRecord(type: "vela/gate", data: .object([
            "callID": .string("c1"), "tool": .string("run_script"), "reason": .string("命令里有 \(Self.secret)"),
            "outcome": .string("denied")]))))
        // 没在表里的自有记录不抹:替换按记录类型定了范围,不是见键就抹
        try session.append(.plugin(PluginRecord(type: "vela/ledger-restart", data: .object([
            "reason": .string("谱系 \(Self.secret)")]))))
        #expect(try await store.flush(session) == true)

        // 内存里的日志还是原文(运行中循环手里的那份不动)
        let memory = session.snapshotEvents()
        #expect(messageTexts(memory).allSatisfy { $0.contains(Self.secret) })
        #expect(streamChunkTexts(memory).contains { $0.contains(Self.secret) })
        #expect(pluginText(memory, type: "vela/observation", key: "text")?.contains(Self.secret) == true)
        #expect(pluginText(memory, type: "vela/gate", key: "reason")?.contains(Self.secret) == true)
        #expect(firstToolCall(memory)?.arguments.contains(Self.secret) == true)

        // 盘上:抹过的行是占位符;只有表外那条自有记录原样留着
        let disk = try logFile(root, "r")
        let lines = disk.split(separator: "\n")
        #expect(lines.filter { $0.contains(Self.mark) }.count >= 5)
        #expect(lines.filter { $0.contains(Self.secret) }.count == 1)
        #expect(disk.contains("谱系 \(Self.secret)"))

        // 读回来是抹过的
        let reborn = try makeBackend(root, redactor: Self.fakeRedactor)
        let reader = try await reborn.open("r", access: .read)
        let back = try await reader.read()
        #expect(messageTexts(back).allSatisfy { $0.contains(Self.mark) && !$0.contains(Self.secret) })
        #expect(streamChunkTexts(back).allSatisfy { !$0.contains(Self.secret) })
        #expect(pluginText(back, type: "vela/observation", key: "text")?.contains(Self.mark) == true)
        #expect(pluginText(back, type: "vela/gate", key: "reason")?.contains(Self.mark) == true)
        #expect(pluginText(back, type: "vela/ledger-restart", key: "reason")?.contains(Self.secret) == true)
        try await reader.close()
        store.remove("r")
        await waitUntilClosed(binding, "r")
    }

    @Test("没有密钥的记录:接抹除器与不接,落盘的内容逐字相同")
    func byteIdenticalWithoutSecrets() async throws {
        let cleanRoot = makeRoot()
        let redactedRoot = makeRoot()
        defer {
            try? FileManager.default.removeItem(at: cleanRoot)
            try? FileManager.default.removeItem(at: redactedRoot)
        }
        // 同一批事件(同 seq、同 time)分别经两个后端落盘,只有接不接抹除器这一个差别。
        // 注:JSONEncoder 没开 .sortedKeys,键序每次写入随机,「文件逐字节相同」在现状下不成立;
        // 这条钉的是抹除器对无密钥内容必须是恒等——读回的事件(内容)逐条相同
        var events: [SessionEvent] = []
        func push(_ data: SessionEventData, surfaceOp: SurfaceOp? = nil) {
            events.append(SessionEvent(seq: SessionSeq(unvalidated: events.count), time: 42, data: data, surfaceOp: surfaceOp))
        }
        push(.turnStart(TurnStartData(turn: 0)))
        push(.userMessage(makeUser("普通的一句")), surfaceOp: .append)
        push(.assistantMessage(AssistantMessageData(
            turn: 0, step: 0, message: makeAssistant("普通回复", calls: [ToolCallBlock(id: "c1", name: "read", arguments: "{\"path\":\"/tmp/x\"}")]),
            stream: [.textChunks(AssistantTextChunkRun(time0: 1, index: 0, dt: [3], texts: ["普通"]))])), surfaceOp: .append)
        push(.toolCall(ToolCallData(turn: 0, step: 0, callId: "c1", name: "read", arguments: "{\"path\":\"/tmp/x\"}")))
        push(.toolResult(ToolResultData(turn: 0, step: 0, message: makeToolResult("c1", "输出内容", isError: true),
                                        error: ToolResultError(name: "read", code: "ok", reason: "普通原因"))), surfaceOp: .append)
        push(.plugin(PluginRecord(type: "vela/observation", data: .object([
            "text": .string("屏幕文字"), "capturedAt": .number(1)]))))
        push(.plugin(PluginRecord(type: "vela/gate", data: .object([
            "reason": .string("普通理由"), "outcome": .string("denied")]))))
        push(.plugin(PluginRecord(type: "vela/utterance", data: .object([
            "text": .string("按住说话那句"), "holdMs": .number(9)]))))
        push(.turnEnd(TurnEndData(turn: 0, reason: .completed)))
        // 恒等:抹除器对没有密钥的文本一个字都不动
        #expect(events.map { $0.redactingFreeText(Self.fakeRedactor) } == events)

        var readBack: [[SessionEvent]] = []
        for (root, redactor) in [(cleanRoot, nil as (@Sendable (String) -> String)?), (redactedRoot, Self.fakeRedactor)] {
            let backend = try makeBackend(root, redactor: redactor)
            let handle = try await backend.create(header: SessionHeader(id: "clean", createdAt: 1_000, isSeeded: false),
                                                  inheritedEventCount: nil)
            try await handle.append(events)
            try await handle.close()
            let reader = try await backend.open("clean", access: .read)
            readBack.append(try await reader.read())
            try await reader.close()
        }
        #expect(readBack[0] == events)
        #expect(readBack[1] == events)
    }

    @Test("写 behind 的活跃路由也抹:窗口到期排空后盘上是占位符")
    func liveRouteRedacted() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let scheduler = VirtualWindowScheduler()
        let backend = try makeBackend(root, redactor: Self.fakeRedactor, scheduler: scheduler)
        let handle = try await backend.create(header: SessionHeader(id: "live", createdAt: 1_000, isSeeded: false),
                                              inheritedEventCount: nil)
        let event = SessionEvent(seq: SessionSeq(unvalidated: 0), time: 42, data: .userMessage(makeUser("口令 \(Self.secret)")))
        handle.enqueueLive(event, reportBackgroundFailure: { _ in Issue.record("后台写盘不该失败") })
        await scheduler.fireFirst()
        let disk = try logFile(root, "live")
        #expect(disk.contains(Self.mark))
        #expect(!disk.contains(Self.secret))
        // 测试手里(内存里)的那份还是原文
        if case .userMessage(let message) = event.data, case .text(let block)? = message.content.first {
            #expect(block.text.contains(Self.secret))
        }
        try await handle.close()
    }

    @Test("每条事件只多一遍线性抹除:1 万字普通文本整段过一次抹除器")
    func singleLinearPass() async throws {
        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            private var seen: [Int] = []
            func record(_ text: String) { lock.withLock { seen.append(text.count) } }
            var lengths: [Int] { lock.withLock { seen } }
        }
        let recorder = Recorder()
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root) { text in
            recorder.record(text)
            return text
        }
        let handle = try await backend.create(header: SessionHeader(id: "once", createdAt: 1_000, isSeeded: false),
                                              inheritedEventCount: nil)
        let long = String(repeating: "字", count: 10_000)
        var events: [SessionEvent] = []
        func push(_ data: SessionEventData) {
            events.append(SessionEvent(seq: SessionSeq(unvalidated: events.count), time: 42, data: data))
        }
        push(.userMessage(UserMessage(id: "u", content: [ContentBlock.text(TextBlock(text: long))], source: .user)))
        push(.turnStart(TurnStartData(turn: 0)))
        push(.turnEnd(TurnEndData(turn: 0, reason: .completed)))
        try await handle.append(events)
        try await handle.close()
        // 一万字整段过一次抹除器,不切块、不逐字节、不重复;SecretRedactor.redact 自身的线性由 MemoryTests 钉住
        #expect(recorder.lengths == [10_000])
    }

    @Test("收尾与错误记录也抹:task-run-end 的结论/补充/没读捎话,retry 的错误,dictation-end 的原因")
    func runEndAndErrorRecordsRedacted() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, binding) = try makeStack(root, redactor: Self.fakeRedactor)
        let session = try store.create("e")
        try session.append(.plugin(PluginRecord(type: "vela/task-run-end", data: .object([
            "result": .string("completed"), "conclusion": .string("结论:口令 \(Self.secret) 已改好"),
            "failureReason": .null, "detail": .null, "noticesRead": .number(1),
            "unreadNotices": .array([.string("捎话里有 \(Self.secret)"), .string("没有密钥的一条")]),
            "usage": .null]))))
        try session.append(.plugin(PluginRecord(type: "vela/task-run-end", data: .object([
            "result": .string("failed"), "failureReason": .string("error"), "detail": .string("命令 \(Self.secret) 跑挂了"),
            "noticesRead": .number(0), "unreadNotices": .array([])]))))
        try session.append(.plugin(PluginRecord(type: "vela/retry", data: .object([
            "attempt": .number(1), "delayMs": .number(500), "error": .string("请求挂着 \(Self.secret) 被拒")]))))
        try session.append(.plugin(PluginRecord(type: "vela/dictation-end", data: .object([
            "outcome": .string("failed"), "reason": .string("注入失败:\(Self.secret)"), "totalMs": .number(9)]))))
        #expect(try await store.flush(session) == true)

        // 内存里的日志还是原文(数组元素也是)
        let memory = session.snapshotEvents()
        #expect(pluginText(memory, type: "vela/task-run-end", key: "conclusion")?.contains(Self.secret) == true)
        #expect(pluginText(memory, type: "vela/task-run-end", key: "detail")?.contains(Self.secret) == true)
        let notices = pluginArrayTexts(memory, type: "vela/task-run-end", key: "unreadNotices")
        #expect(notices.count == 2)
        #expect(notices.contains { $0.contains(Self.secret) })
        #expect(pluginText(memory, type: "vela/retry", key: "error")?.contains(Self.secret) == true)
        #expect(pluginText(memory, type: "vela/dictation-end", key: "reason")?.contains(Self.secret) == true)

        // 盘上:自由文本全换成占位符;结构字段(failureReason 的枚举写法)原样
        let disk = try logFile(root, "e")
        #expect(!disk.contains(Self.secret))
        #expect(disk.contains(Self.mark))
        #expect(disk.contains("\"failureReason\":\"error\""))
        #expect(disk.contains("没有密钥的一条"))

        // 读回来是抹过的
        let reborn = try makeBackend(root, redactor: Self.fakeRedactor)
        let reader = try await reborn.open("e", access: .read)
        let back = try await reader.read()
        #expect(pluginText(back, type: "vela/task-run-end", key: "conclusion")?.contains(Self.mark) == true)
        #expect(pluginArrayTexts(back, type: "vela/task-run-end", key: "unreadNotices").contains { $0.contains(Self.mark) })
        #expect(pluginArrayTexts(back, type: "vela/task-run-end", key: "unreadNotices").contains("没有密钥的一条"))
        #expect(pluginText(back, type: "vela/retry", key: "error")?.contains(Self.mark) == true)
        #expect(pluginText(back, type: "vela/dictation-end", key: "reason")?.contains(Self.mark) == true)
        try await reader.close()
        store.remove("e")
        await waitUntilClosed(binding, "e")
    }

    @Test("强类型事件里的错误描述也抹:出错收尾、插件叫停、压缩失败")
    func typedErrorsRedacted() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, binding) = try makeStack(root, redactor: Self.fakeRedactor)
        let session = try store.create("f")
        try session.append(.turnStart(TurnStartData(turn: 0)))
        try session.append(.turnEnd(TurnEndData(turn: 0, reason: .error(LlmFailure(message: "回显了 \(Self.secret)", code: "UNKNOWN")))))
        try session.append(.turnStart(TurnStartData(turn: 1)))
        try session.append(.turnEnd(TurnEndData(turn: 1, reason: .aborted(reason: .hook(reason: "钩子说 \(Self.secret)")))))
        try session.append(.compactionStart(CompactionStartData(compactionId: "c", turn: nil)))
        try session.append(.compactionEnd(CompactionEndData(compactionId: "c", error: "摘要失败 \(Self.secret)")))
        #expect(try await store.flush(session) == true)

        let disk = try logFile(root, "f")
        #expect(!disk.contains(Self.secret))
        #expect(disk.contains("回显了 \(Self.mark)") && disk.contains("钩子说 \(Self.mark)") && disk.contains("摘要失败 \(Self.mark)"))
        #expect(disk.contains("UNKNOWN"))
        store.remove("f")
        await waitUntilClosed(binding, "f")
    }

    // MARK: 投影缓存文档

    @Test("投影缓存文档也抹:收件口与任务步的自由文本替换,调用 id 不动")
    func cacheDocumentRedacted() async throws {
        let root = makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = try makeBackend(root, redactor: Self.fakeRedactor)
        let store = SessionStore()
        let registry = SessionProjectionRegistry(store: store)
        _ = try registry.register(InboxProjection())
        _ = try registry.register(TaskStepsProjection())
        let binding = SessionPersistenceBinding(store: store, persistence: backend)
        let cache = try SessionProjectionCache(registry: registry, store: store, root: root, textRedactor: Self.fakeRedactor)
        let session = try store.create("c")
        try appendUser(session, text: "口令 \(Self.secret)")
        try appendStepStart(session, turn: 0, step: 0)
        try appendToolCall(session, turn: 0, step: 0, callId: "c9")
        try appendToolResult(session, turn: 0, step: 0, callId: "c9", text: "结果里有 \(Self.secret)")
        try appendStepEnd(session, turn: 0, step: 0)
        // 收件口里排一条没读的:队列里的 UserMessage 也带原文
        try session.append(.agentInboxSpliced(InboxSplice(target: .nextTurn, start: 0,
                                                          inserted: [makeUser("排队的话 \(Self.secret)")])))
        try await cache.write(session)

        let doc = String(decoding: try Data(contentsOf: root.appendingPathComponent("session_projcache/sessions/c.json")),
                         as: UTF8.self)
        #expect(doc.contains(Self.mark))
        #expect(!doc.contains(Self.secret))
        #expect(doc.contains("\"c9\"")) // 结构字段(调用 id)不动,任务卡按它找全文
        store.remove("c")
        await waitUntilClosed(binding, "c")
    }
}
