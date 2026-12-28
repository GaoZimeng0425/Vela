import AgentCore
import AppKit
import Testing
import TestWaits
@testable import Session
@testable import Vela

/// 审批来了读屏念一句,同一件只念一次。不开任何窗口:审批多半来在 Vela 不在前台的时候
@MainActor
@Suite("审批的读屏播报", .windowTurn, .timeLimit(.minutes(3)))
struct TaskPanelAnnouncementTests {
    private final class Heard { var lines: [String] = [] }

    /// 任务面板的控制器启动时就建好;只建控制器,不调 apply(),什么窗也不开
    private func withPanel(_ body: @MainActor (TaskCardApprover, Heard) async throws -> Void) async throws {
        _ = NSApplication.shared
        let suite = "vela.tests.announce.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let heard = Heard()
        let approvals = TaskCardApprover()
        let panel = TaskPanelController(feed: ChatFeed(), actions: ChatTaskActions(approvals: approvals, stop: nil, stepDetail: { _, _ in nil }),
                                        defaults: defaults, announce: { heard.lines.append($0) })
        defer { withExtendedLifetime(panel) {} }
        try await body(approvals, heard)
    }

    private func ask(_ approvals: TaskCardApprover, _ taskID: String, _ reason: String) async -> Task<Approval, Never> {
        let count = approvals.waitingCount
        let task = Task { await approvals.approver(for: taskID).approve(reason: reason, alwaysRule: nil) }
        // 并行的窗口测试占着主线程,默认的 5 秒会等满(同 ChatWindowApprovalProbe)
        #expect(await TestWaits.untilOnMain(within: ChatWindowApprovalProbe.patience) { approvals.waitingCount == count + 1 })
        return task
    }

    private func answer(_ approvals: TaskCardApprover, _ taskID: String) throws {
        let card = try #require(approvals.pending.first { $0.taskID == taskID })
        approvals.answer(requestID: card.requestID, decision: .allowed, from: .phone)
    }

    @Test("来一件念一次;又来一件、答掉它,剩下的那件不重念;同一条命令再来问是新的一件,要念")
    func announcesEachRequestOnce() async throws {
        try await withPanel { approvals, heard in
            let first = await ask(approvals, "t1", "执行命令?\ngit push")
            #expect(heard.lines == ["待放行:执行命令?git push"])
            let second = await ask(approvals, "t2", "退出「终端」?")
            #expect(heard.lines == ["待放行:执行命令?git push", "待放行:退出「终端」?"])
            try answer(approvals, "t2")
            #expect(await TestWaits.value(second, within: ChatWindowApprovalProbe.patience) == .allowed)
            #expect(heard.lines.count == 2)
            try answer(approvals, "t1")
            #expect(await TestWaits.value(first, within: ChatWindowApprovalProbe.patience) == .allowed)
            let again = await ask(approvals, "t1", "执行命令?\ngit push")
            #expect(heard.lines == ["待放行:执行命令?git push", "待放行:退出「终端」?", "待放行:执行命令?git push"])
            again.cancel()
        }
    }

    @Test("同一件任务里排着的,轮到它挂出来才念;好几行的命令只念第一行,说清一共几行")
    func queuedAndMultiline() async throws {
        try await withPanel { approvals, heard in
            let first = await ask(approvals, "t1", "执行命令?\nls")
            let queued = await ask(approvals, "t1", "执行命令?\ncd a\nls\npwd")
            #expect(heard.lines == ["待放行:执行命令?ls"])
            try answer(approvals, "t1")
            #expect(await TestWaits.value(first, within: ChatWindowApprovalProbe.patience) == .allowed)
            #expect(heard.lines == ["待放行:执行命令?ls", "待放行:执行命令?cd a,命令共 3 行"])
            queued.cancel()
        }
    }

    @Test("命令后面接着的脚本行不算命令的行数")
    func scriptLinesNotCounted() async throws {
        try await withPanel { approvals, heard in
            let card = await ask(approvals, "t1", "执行命令?\nbash a.sh\n\n\(ScriptRule.hitsHeader)共 1 处):\n~/a.sh:1  rm x")
            #expect(heard.lines == ["待放行:执行命令?bash a.sh"])
            card.cancel()
        }
    }
}
