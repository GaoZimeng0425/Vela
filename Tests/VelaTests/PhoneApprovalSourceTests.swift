import AgentCore
import Foundation
import RemoteBridge
import RemoteBridgeProto
import TaskBoard
import Testing
import TestWaits
@testable import Session
@testable import Vela

/// 手机端放行的数据源(ADR-0036 第 3.5 节):对着真的放行中心记事件日志,折算卡片与结局;
/// 装配(`PhoneApprovalSource.wired`)返回的服务清单。
@MainActor
@Suite("PhoneApprovalSource", .timeLimit(.minutes(1)))
struct PhoneApprovalSourceTests {
    /// 任务卡假表:任务卡怎么读是数据源构造时给的闭包,表单独放着,测试里直接改
    @MainActor
    private final class CardTable {
        var cards: [String: (instruction: String, kind: String?)] = [:]
    }

    /// 真放行中心 + 数据源(任务卡拨成假表),事件日志直接从数据源读
    @MainActor
    final class Rig {
        let approvals: TaskCardApprover
        let source: PhoneApprovalSource
        private let table: CardTable
        /// 任务卡假表(taskID → 说明与类型);不在表里 = 读不出
        var cards: [String: (instruction: String, kind: String?)] {
            get { table.cards }
            set { table.cards = newValue }
        }

        /// onChange 叫过的次数
        private(set) var changes = 0

        init(timeout: Duration = .seconds(1_800), logLimit: Int = PhoneApprovalSource.logLimit,
             sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
            let table = CardTable()
            approvals = TaskCardApprover(timeout: timeout, sleep: sleep)
            source = PhoneApprovalSource(approvals: approvals, logLimit: logLimit, taskCard: { table.cards[$0] })
            self.table = table
            source.onChange = { [weak self] in self?.changes += 1 }
        }

        /// 让一件任务挂出一张放行卡,交回那张卡(挂着的请求)
        func show(_ taskID: String, reason: String, alwaysScope: String? = nil) async throws -> TaskCardApprover.Pending {
            let rule = alwaysScope.map { AlwaysRule(key: "k-\(taskID)", scope: $0) }
            let waiting = Task { await approvals.approver(for: taskID).approve(reason: reason, alwaysRule: rule) }
            guard await TestWaits.first(of: approvals.$pending, where: { !$0.isEmpty }) != nil else {
                waiting.cancel()
                Issue.record("卡没挂出来")
                throw CancellationError()
            }
            return approvals.pending[0]
        }

        /// 同上,整个请求由测试给(带范围、只问一次)
        func show(_ taskID: String, _ request: ApprovalRequest) async throws -> TaskCardApprover.Pending {
            let waiting = Task { await approvals.approver(for: taskID).approve(request) }
            guard await TestWaits.first(of: approvals.$pending, where: { !$0.isEmpty }) != nil else {
                waiting.cancel()
                Issue.record("卡没挂出来")
                throw CancellationError()
            }
            return approvals.pending[0]
        }

        /// 按编号答(Mac 侧 / 手机侧都走放行中心)
        @discardableResult
        func answer(_ card: TaskCardApprover.Pending, _ decision: Approval,
                    from origin: TaskCardApprover.AnswerOrigin = .phone) -> Bool {
            approvals.answer(requestID: card.requestID, decision: decision, from: origin) == .answered
        }

        /// 读数据源的事件(序号升序)
        var events: [RemoteApprovalEvent] { source.events(after: 0) ?? [] }
    }

    // MARK: - 折算:卡片

    @Test("问的话与命令块:第一行是问的话,第二行起整段是命令;一行说明没有命令")
    func questionAndCommandSplit() async throws {
        let rig = Rig()
        let multi = try await rig.show("t-1", reason: "执行命令?\ngit status -s\n--long")
        let card = rig.source.snapshot().pending[0]
        #expect(card.requestID == multi.requestID)
        #expect(card.question == "执行命令?")
        #expect(card.command == "git status -s\n--long")
        let single = Self.split("退出「备忘录」?")
        #expect(single.question == "退出「备忘录」?" && single.command.isEmpty)
        rig.answer(multi, .denied)
    }

    @Test("「始终允许」的范围:说得出随卡整句下发,说不出缺省(手机不出这个按钮)")
    func alwaysScopeCarried() async throws {
        let rig = Rig()
        let withScope = try await rig.show("t-1", reason: "执行命令?\ngit status", alwaysScope: "命令头「git status」")
        let shown = rig.source.snapshot().pending[0]
        #expect(shown.hasAlwaysScope && shown.alwaysScope == "「始终允许」会记住:命令头「git status」")
        rig.answer(withScope, .denied)

        let plain = try await rig.show("t-2", reason: "调用 MCP 工具?")
        let second = rig.source.snapshot().pending[0]
        #expect(!second.hasAlwaysScope)
        // 手机答「始终允许」而这张卡没有可记的范围:不生效,请求仍挂着
        #expect(rig.source.answer(requestID: plain.requestID, decision: .always) == .alwaysNotOffered)
        #expect(rig.source.snapshot().pending.count == 1)
        // 卡上没带 conversation_scope:手机答「本次一直同意」同样不生效;编号不认识的照旧按已结束
        #expect(rig.source.answer(requestID: plain.requestID, decision: .conversation) == .conversationNotOffered)
        #expect(rig.source.answer(requestID: "nobody", decision: .conversation) == .notPending)
        #expect(rig.source.snapshot().pending.count == 1)
        rig.answer(plain, .denied)
    }

    @Test("「本次一直同意」:范围拼成整句下发;手机答它记成本次同意,流上报 ALLOW_CONVERSATION")
    func conversationAllow() async throws {
        let rig = Rig()
        let card = try await rig.show("t-1", ApprovalRequest(reason: "执行命令?\nls", conversationScope: "普通命令"))
        let shown = rig.source.snapshot().pending[0]
        #expect(shown.conversationScope == "「本次一直同意」会记到这场对话结束:普通命令")
        #expect(!shown.onceNotOffered)

        #expect(rig.source.answer(requestID: card.requestID, decision: .conversation) == .answered)
        guard case .resolved(let resolved) = rig.events[1].kind else {
            Issue.record("第二笔应是 resolved"); return
        }
        #expect(resolved.decision == .allowConversation)
        #expect(resolved.text == "已在手机上同意,这场对话里不再问")
    }

    @Test("只问一次的卡:下发 once_not_offered;旧手机答「放行」照收,按本次同意报")
    func onceNotOffered() async throws {
        let rig = Rig()
        let card = try await rig.show(
            "t-1", ApprovalRequest(reason: "要用前台吗?", conversationScope: "用前台,不分应用", offersOnce: false))
        #expect(rig.source.snapshot().pending[0].onceNotOffered)

        #expect(rig.source.answer(requestID: card.requestID, decision: .allow) == .answered)
        guard case .resolved(let resolved) = rig.events[1].kind else {
            Issue.record("第二笔应是 resolved"); return
        }
        #expect(resolved.decision == .allowConversation)
        #expect(resolved.text == "已同意这场对话里用前台")
    }

    @Test("任务说明与类型从任务看板读;读不出说明写「读不出」、类型留空")
    func taskInfoFromLedger() async throws {
        let rig = Rig()
        rig.cards["t-1"] = (instruction: "整理下载目录", kind: "files")
        let known = try await rig.show("t-1", reason: "执行命令?\nls")
        var card = rig.source.snapshot().pending[0]
        #expect(card.taskInstruction == "整理下载目录" && card.taskKind == "files")
        rig.answer(known, .denied)

        // 主 Agent 的放行没有任务卡:读不出
        let unknown = try await rig.show("main", reason: "调用 MCP 工具?")
        card = rig.source.snapshot().pending[0]
        #expect(card.taskInstruction == "读不出" && card.taskKind.isEmpty)
        rig.answer(unknown, .denied)
    }

    @Test("时刻:挂出与到点随卡下发,到点在挂出后一个缺省时限(30 分钟)")
    func timesCarried() async throws {
        let rig = Rig()
        let card = try await rig.show("t-1", reason: "执行命令?\nls")
        let request = rig.source.snapshot().pending[0]
        #expect(request.createdAtMs > 0)
        #expect(request.deadlineMs - request.createdAtMs == 1_800_000)
        rig.answer(card, .denied)
    }

    // MARK: - 结局

    @Test("结局文案与决定:两边答的、始终允许,各自写清哪边答的")
    func answeredTexts() async throws {
        let rig = Rig()
        #expect(Self.text(.answered(.denied, from: .mac)) == "已在 Mac 上拒绝")
        #expect(Self.text(.answered(.allowed, from: .mac)) == "已在 Mac 上放行")
        #expect(Self.text(.answered(.always, from: .mac)) == "已在 Mac 上始终允许")
        #expect(Self.text(.answered(.denied, from: .phone)) == "已在手机上拒绝")
        #expect(Self.text(.answered(.allowed, from: .phone)) == "已在手机上放行")
        #expect(Self.text(.answered(.always, from: .phone)) == "已在手机上始终允许")

        // 流上的 resolved 与文案一致:手机放行
        let card = try await rig.show("t-1", reason: "执行命令?\nls")
        rig.answer(card, .allowed)
        guard case .resolved(let resolved) = rig.events[1].kind else {
            Issue.record("第二笔应是 resolved"); return
        }
        #expect(resolved.outcome == .answered)
        #expect(resolved.decision == .allow)
        #expect(resolved.text == "已在手机上放行")
        #expect(rig.source.snapshot().pending.isEmpty) // 结了的从「在等的」表里出去
    }

    @Test("超时与运行被停:outcome 与文案各归各,decision 是 UNSPECIFIED")
    func timeoutAndStopTexts() async throws {
        // 到点由测试说:按墙钟等,忙时超时会抢在下面的取消前面
        let (due, expire) = AsyncStream.makeStream(of: Void.self)
        let rig = Rig(sleep: { _ in
            for await _ in due { break }
            try Task.checkCancellation()
        })
        // 超时:到点没人答,按拒绝收尾
        Task { await rig.approvals.approver(for: "t-1").approve(reason: "执行命令?\nls", alwaysRule: nil) }
        guard await TestWaits.untilOnMain({ rig.events.count >= 1 }) else { return }
        expire.yield()
        // 没等到就停:等待自己已经记了失败,接着下标会越界,把整个测试进程带崩(高负载的门禁下踩到过)
        guard await TestWaits.untilOnMain({ rig.events.count >= 2 }) else { return }
        guard case .resolved(let resolved) = rig.events[1].kind else {
            Issue.record("第二笔应是 resolved"); return
        }
        #expect(resolved.outcome == .timedOut && resolved.decision == .unspecified)
        #expect(resolved.text == "超时按拒绝")

        // 运行被停:卡还挂着,运行侧取消
        let waiting = Task { await rig.approvals.approver(for: "t-2").approve(reason: "执行命令?\nls", alwaysRule: nil) }
        #expect(await TestWaits.first(of: rig.approvals.$pending) { !$0.isEmpty } != nil)
        waiting.cancel()
        guard await TestWaits.untilOnMain({ rig.events.count >= 4 }) else { return }
        guard case .resolved(let stop) = rig.events[3].kind else {
            Issue.record("第四笔应是 resolved"); return
        }
        #expect(stop.outcome == .runStopped && stop.decision == .unspecified)
        #expect(stop.text == "任务被停止,按拒绝")
    }

    @Test("因用户说了新话撤下:outcome 是 WITHDRAWN,decision 是 UNSPECIFIED,文案写明没有执行")
    func withdrawnText() async throws {
        let rig = Rig()
        _ = try await rig.show("main", reason: "执行命令?\nls")
        rig.approvals.withdraw(taskID: "main")
        guard case .resolved(let resolved) = rig.events[1].kind else {
            Issue.record("第二笔应是 resolved"); return
        }
        #expect(resolved.outcome == .withdrawn && resolved.decision == .unspecified)
        #expect(resolved.text == "你说了新的话,已撤下,没有执行")
        #expect(rig.source.snapshot().pending.isEmpty)
    }

    @Test("Mac 上答的:结局 outcome 是 ANSWERED_ON_MAC,文案写清 Mac")
    func answeredOnMac() async throws {
        let rig = Rig()
        let card = try await rig.show("t-1", reason: "执行命令?\nls", alwaysScope: "命令头「ls」")
        rig.answer(card, .always, from: .mac)
        guard case .resolved(let resolved) = rig.events[1].kind else {
            Issue.record("第二笔应是 resolved"); return
        }
        #expect(resolved.outcome == .answeredOnMac && resolved.decision == .always)
        #expect(resolved.text == "已在 Mac 上始终允许")
    }

    // MARK: - 日志与增量

    @Test("事件日志:序号 1 起连续;增量按位置取,已追平回空;snapshot 带此刻序号")
    func eventLogAndIncrement() async throws {
        let rig = Rig()
        #expect(rig.source.snapshot().sequence == 0) // 一条都还没发过
        let first = try await rig.show("t-1", reason: "执行命令?\nls")
        #expect(rig.source.snapshot().sequence == 1)
        #expect(rig.source.snapshot().pending.map(\.requestID) == [first.requestID])
        rig.answer(first, .allowed)
        let second = try await rig.show("t-1", reason: "第二张")
        rig.answer(second, .denied)

        #expect(rig.events.map(\.sequence) == [1, 2, 3, 4])
        // 增量按各自的位置:客户端在 1 号,拿到 2 号起的;追平了回空
        #expect(rig.source.events(after: 1)?.map(\.sequence) == [2, 3, 4])
        #expect(rig.source.events(after: 4) == [])
        #expect(rig.changes == 4) // 挂出与结束各叫一次
    }

    @Test("日志翻出去了:给不出完整的增量回 nil(服务让流收尾,客户端重开拿整份)")
    func rotatedLogReturnsNil() async throws {
        let rig = Rig(logLimit: 3)
        // 两张卡走完一整个来回(挂出 + 结局 × 2 = 4 条),日志只剩最新 3 条
        let first = try await rig.show("t-1", reason: "第一张")
        rig.answer(first, .allowed)
        let second = try await rig.show("t-1", reason: "第二张")
        rig.answer(second, .denied)
        // 客户端还在 0 号:1 号已经翻出去了,给不出完整的增量(从 0 号读也是空)
        #expect(rig.source.events(after: 0) == nil)
        #expect(rig.events.isEmpty)
        // 已在日志里的那一段照旧给得出,追平了回空
        #expect(rig.source.events(after: 1)?.map(\.sequence) == [2, 3, 4])
        #expect(rig.source.events(after: 4) == [])
    }

    @Test("wired 接线:数据源已订阅放行中心,服务清单回的是同一个服务实例")
    func wiring() {
        let approvals = TaskCardApprover()
        let ledger = TaskLedger(appSource: "test")
        let wired = PhoneApprovalSource.wired(approvals: approvals, ledger: ledger)
        #expect(approvals.onPending != nil && approvals.onSettled != nil) // 数据源订阅上了
        let services = wired.services()
        #expect(services.count == 1)
        #expect(services[0] as? RemoteApprovalService === wired.service)
    }

    /// 拆分是纯函数,直接验边界(测试里给结局文案也直接对着表验)
    private static func split(_ reason: String) -> (question: String, command: String) {
        PhoneApprovalSource.split(reason)
    }

    private static func text(_ outcome: TaskCardApprover.Outcome) -> String {
        PhoneApprovalSource.text(of: outcome)
    }
}
