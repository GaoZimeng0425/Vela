import AgentCore
import EventCore
import Foundation
import Testing
import TestTempRoot
@testable import Session
@testable import Vela

/// 同意记忆的接线(ADR-0025 第 9 节):派活绑哪一份、捎话叫起来换哪一份、组装根接没接上
@MainActor
@Suite("审批:接线", .timeLimit(.minutes(1)))
struct ApprovalWiringTests {
    private typealias Model = WorkerAgentPoolTests.Model

    @Test("主 Agent 派出去的任务绑当前这场")
    func mainDispatchBindsCurrent() async throws {
        let main = Model([MainAgentNodeTests.dispatch("desktop", "列一下"), WorkerAgentPoolTests.say("派了")])
        let worker = Model([WorkerAgentPoolTests.say("好")], holding: [1])
        let rig = await MainAgentNodeTests().makeRig(main: main, worker: worker)
        let book = ConversationBook()
        rig.tools.conversations = book
        await MainAgentNodeTests().type(rig.hub, "列一下")
        try await rig.until { worker.requests.count == 1 }
        #expect(book.approvals(for: "t-1") === book.current)
        worker.release(1)
    }

    @Test("下级沿用派它的那件任务的那份,不是当前这场")
    func childInheritsParent() async throws {
        let permissions = PermissionState()
        let book = permissions.conversations
        let model = TaskScriptModel()
        model.script("t1", [DispatchRig.send("rewrite", "子任务"), DispatchRig.say("收口")])
        model.script("c1", [DispatchRig.say("好")], holding: [1])
        let rig = try await DispatchRig.make(model, permissions: permissions)
        let parents = book.current
        book.bind("t1", to: parents)
        book.startConversation() // 派子任务时主 Agent 已经换了对话
        await rig.dispatch("t1")
        try await rig.until { model.requests("c1").count == 1 }
        #expect(book.approvals(for: "c1") === parents && parents !== book.current)
        model.release("c1", 1)
        try await rig.done("c1")
    }

    @Test("做完的任务被捎话叫起来:主 Agent 发的换成当前这场")
    func revivedByMainRebinds() async throws {
        let permissions = PermissionState()
        let book = permissions.conversations
        let model = TaskScriptModel()
        model.script("t1", [DispatchRig.say("做完了"), DispatchRig.say("又做完了")], holding: [2])
        let rig = try await DispatchRig.make(model, permissions: permissions)
        let old = book.current
        book.bind("t1", to: old)
        await rig.dispatch("t1")
        try await rig.done("t1")
        book.startConversation()
        #expect(book.approvals(for: "t1") === old)
        await rig.rig.hub.receive(SourceEvent(id: "n1", type: "task.desktop.notice", subject: "t1",
                                              body: .object(["text": .string("再改改")])), from: "main")
        try await rig.until { model.requests("t1").count == 2 }
        #expect(book.approvals(for: "t1") === book.current)
        model.release("t1", 2)
    }

    /// AppEnvironment 在单测里建不起来,照源码核对:少接一处不会编译报错,只会悄悄退回默认(不认控件、不告知、各记各的)
    @Test("组装根:落点控件与前台告知两处都接,记忆是同一个,记忆一变就复查挂着的卡")
    func appEnvironmentIsWired() throws {
        let sources = URL(fileURLWithPath: #filePath) // feat-test 读:Sources/
            .deletingLastPathComponent().appendingPathComponent("../../Sources/Vela").standardized
        let app = try String(contentsOf: sources.appendingPathComponent("AppEnvironment.swift"), encoding: .utf8)
        func count(_ text: String) -> Int { app.components(separatedBy: text).count - 1 }
        #expect(count("landingControls: { actionTarget.controls(for: $0, elements: snapshotter) }") == 1) // 主 Agent 的
        #expect(count("landingControls: desktop.landingControls") == 1) // 干活 Agent 的
        #expect(count("onForeground: desktop.onForeground") == 1)
        #expect(count("inspectScripts: { await scriptInspector.inspect($0, from: $1 ? scriptInspector.home : nil) }") == 1) // 主 Agent 的
        #expect(count("inspectScripts: desktop.inspectScripts") == 1) // 干活 Agent 的
        #expect(count("mainTools.conversations = permissionState.conversations") == 1)
        #expect(count("mcp.guardConsent(permissionState)") == 1) // MCP 定义变了撤同意
        #expect(count("permissions: permissionState) { [chatFeed] text in") == 1) // 插件同理
        #expect(count("permissionState.conversations.onChange") == 1 && count("permissionState.onChange") == 1
            && count("approvals.recheckCovered()") == 2)
        #expect(count("ConversationBook(") == 0)
    }
}
