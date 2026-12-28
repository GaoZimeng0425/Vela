import AgentCore
import Foundation
import Testing
@testable import Session
@testable import SessionCore

@Suite("这场会话里出现过的网址(ADR-0048 第 8 条)")
struct WebAddressLookupTests {
    private func event(_ seq: Int, _ data: SessionEventData, _ op: SurfaceOp? = nil) throws -> SessionEvent {
        SessionEvent(seq: try SessionSeq(seq), time: 0, data: data, surfaceOp: op)
    }

    private func said(_ text: String, id: String = "event:1", op: SurfaceOp = .append) throws -> SessionEvent {
        try event(0, .userMessage(SessionCore.UserMessage(id: id, content: [.text(TextBlock(text: text))], source: .user)), op)
    }

    private func called(_ tool: String, result: String, arguments: String = "{}", ok: Bool = true) throws -> [SessionEvent] {
        let message = ToolResultMessage(id: "r", content: [.text(TextBlock(text: result))],
                                        source: ToolMessageSource(callId: "c"), toolCallId: "c", isError: ok ? nil : true)
        return [try event(1, .toolCall(ToolCallData(turn: 1, step: 1, callId: "c", name: tool, arguments: arguments))),
                try event(2, .toolResult(ToolResultData(turn: 1, step: 1, message: message)), .append)]
    }

    private func covers(_ events: [SessionEvent]) throws -> Bool {
        WebAddressLookup.covers(try WebAddress.check("https://a.com/x?d=1").get(), in: events)
    }

    private let link = "https://a.com/x?d=1"

    @Test("输入不分来源(定时除外)", arguments: [ChatFeed.Source.voice, .text, .phone, .webhook, .plugin])
    func inputs(source: ChatFeed.Source) throws {
        #expect(try covers([said(EventInputLabel.render(source: source, title: "t", body: "看 \(link)"))]))
    }

    @Test("模型写的不算:任务结果、捎话、系统插话、派活说明、插件动作的结果、子任务叫回来的")
    func modelWritten() throws {
        for text in [EventInputLabel.render(source: .task, title: "任务 1", body: link), "〔主 Agent 捎话〕\n\(link)",
                     MainAgentInput.systemNotice(title: "t", text: link), "〔任务 1 · desktop〕\n读 \(link)",
                     EventInputLabel.render(source: .plugin, title: "slack 的 send 有结果了", body: link),
                     "〔插件清单〕\n\(link)"] {
            #expect(try !covers([said(text)]), "\(text)")
        }
        #expect(try !covers([said(EventInputLabel.render(source: .text, title: "t", body: link), id: "result:1")]))
    }

    @Test("干活 Agent 的开场:只有外来资料段算")
    func material() throws {
        let task = "〔任务 1 · desktop · 有资料段〕\n处理一下" + WorkerAgentRunner.materialSeparator + link
        #expect(try covers([said(task)]))
        let instructed = "〔任务 1 · desktop · 有资料段〕\n\(link)" + WorkerAgentRunner.materialSeparator + "无"
        #expect(try !covers([said(instructed)]))
    }

    @Test("压缩摘要不算;被盖掉的原话仍查得到")
    func compaction() throws {
        let labelled = EventInputLabel.render(source: .text, title: "t", body: link)
        let summary = try said(labelled, op: .replace(startSeq: SessionSeq(0), endSeq: SessionSeq(0)))
        #expect(try !covers([summary]))
        #expect(try covers([said(labelled), summary]))
    }

    @Test("web_search / web_fetch 做成的结果算;别的工具、失败的、搜索词里回显的不算")
    func results() throws {
        for tool in ["web_search", "web_fetch"] {
            #expect(try covers(called(tool, result: "第一行\n网址:\(link)", arguments: #"{"url":"https://b.com","query":"q"}"#)))
            #expect(try !covers(called(tool, result: link, ok: false)))
        }
        #expect(try !covers(called("run_script", result: link)))
        #expect(try !covers(called("web_search", result: "没找到 \(link)", arguments: #"{"query":"https://a.com/x?d=1"}"#)))
    }
}

private final class Approver: Approving, @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [ApprovalRequest] = []
    var requests: [ApprovalRequest] { lock.withLock { asked } }

    func approve(_ request: ApprovalRequest) async -> Approval {
        lock.withLock { asked.append(request) }
        return .allowed
    }
}

private struct Fetching: ToolExecuting {
    let specs = [ToolSpec(name: "web_fetch", description: "", parameters: [])]
    func execute(_ call: ToolCall) async throws -> ToolResult { .success("读到了") }
}

@MainActor
@Suite("读网页的放行接线", .timeLimit(.minutes(1)))
struct WebFetchChainTests {
    @Test("会话里给过的网址不问,多带参数的问,能按主机始终允许")
    func chain() async throws {
        let session = try SessionLog(id: "web")
        try session.append(.userMessage(SessionCore.UserMessage(
            id: "event:1", content: [.text(TextBlock(text: EventInputLabel.render(source: .text, title: "t", body: "https://a.com/x")))],
            source: .user)), surfaceOp: .append)
        let approver = Approver()
        let screen = ScreenSession(holder: .init(id: "main", label: "主"), occupancy: ScreenOccupancy(),
                                   observation: .never, context: nil)
        let permissions = PermissionState(mode: .standard, alwaysRules: [])
        let chain = agentExecutorChain(tools: Fetching(), desktop: .none, screen: screen, observesScreen: false,
                                       approver: approver, permissions: permissions,
                                       conversation: ConversationApprovals(), session: session)
        _ = try await chain.execute(ToolCall(id: "1", name: "web_fetch", args: ["url": "http://a.com/x/"]))
        #expect(approver.requests.isEmpty)
        _ = try await chain.execute(ToolCall(id: "2", name: "web_fetch", args: ["url": "https://a.com/x?d=1"]))
        #expect(approver.requests.map(\.alwaysScope) == ["读 a.com 的网页"])
        let refused = try await chain.execute(ToolCall(id: "3", name: "web_fetch", args: ["url": "http://127.0.0.1/"]))
        #expect(!refused.ok && approver.requests.count == 1)
    }
}
