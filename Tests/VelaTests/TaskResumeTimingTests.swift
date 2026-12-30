import AgentCore
import EventCore
import Foundation
import TaskBoard
import Testing
import TestTempRoot
import TestWaits
@testable import Session
@testable import Vela

/// 捎话与停止卡在各个空当里到达(ADR-0042 第 5 条)
@MainActor
@Suite("接着做的时机", .timeLimit(.minutes(5)))
struct TaskResumeTimingTests {
    typealias Model = WorkerAgentPoolTests.Model
    typealias Rig = WorkerAgentPoolTests.Rig

    /// 闸门里要做的事:测试体在装配好之后填进去,每个只跑一次
    @MainActor
    final class Gate {
        var rig: Rig?
        private var actions: [(WorkerAgentRunner.GatePoint, Int, (Rig) async -> Void)] = []
        private var seen: [WorkerAgentRunner.GatePoint: Int] = [:]

        /// 第 `nth` 次走到 `point` 时做 `action`
        func at(_ point: WorkerAgentRunner.GatePoint, nth: Int = 1, _ action: @escaping (Rig) async -> Void) {
            actions.append((point, nth, action))
        }

        func hit(_ point: WorkerAgentRunner.GatePoint) async {
            seen[point, default: 0] += 1
            guard let rig else { return }
            for (where_, nth, action) in actions where where_ == point && nth == seen[point] { await action(rig) }
        }
    }

    private let base = WorkerAgentPoolTests()

    private func say(_ text: String) -> AgentCore.AssistantMessage { WorkerAgentPoolTests.say(text) }

    private func rig(_ model: Model, _ gate: Gate, root: URL? = nil) async throws -> Rig {
        let directory = root ?? TestTempRoot.url.appendingPathComponent("task-timing-\(UUID().uuidString)")
        let rig = await base.makeRig(model, sessions: try AgentSessions(root: directory, warnings: { _ in }),
                                     gate: { point, _ in await gate.hit(point) })
        gate.rig = rig
        return rig
    }

    private static func send(_ rig: Rig, _ type: String, _ text: String = "") async {
        await rig.hub.receive(SourceEvent(id: UUID().uuidString, type: type, subject: "t1",
                                          body: .object(["text": .string(text)])), from: "main")
    }

    private static func notice(_ rig: Rig, _ text: String) async {
        await send(rig, "task.desktop.notice", text)
    }

    /// 发一句捎话,等节点收下
    private static func deliveredNotice(_ rig: Rig, _ text: String) async {
        let before = handled(rig, "task.desktop.notice")
        await notice(rig, text)
        _ = await TestWaits.untilOnMain { handled(rig, "task.desktop.notice") > before }
    }

    private static func handled(_ rig: Rig, _ type: String) -> Int {
        rig.nodes["desktop"]?.handledTypes.filter { $0 == type }.count ?? 0
    }

    private func dispatch(_ rig: Rig) async {
        await rig.hub.receive(SourceEvent(id: "d", type: "task.desktop", subject: "t1",
                                          body: .object(["instruction": .string("打开备忘录")])), from: "main")
    }

    private func finished(_ rig: Rig, round: Int) async throws {
        try await rig.until {
            rig.board.card(taskID: "t1").map { $0.round == round && $0.column.isFinished } ?? false
        }
        await rig.pool.drainEmits()
    }

    private func undelivered(_ rig: Rig) -> [String] {
        let events = (try? rig.store.events(in: 0...Int.max).events) ?? []
        return events.filter { $0.type == "task.undelivered" }.map(\.summary)
    }

    private func history(_ model: Model) -> String { String(describing: model.requests.last?.items) }

    @Test("接着做的会话不是这件任务的:不打开,开着的那场也不收起")
    func foreignSession() async throws {
        let root = TestTempRoot.url.appendingPathComponent("task-timing-\(UUID().uuidString)")
        let sessions = try AgentSessions(root: root, warnings: { _ in })
        let main = try sessions.create(kind: "main")
        let runner = WorkerAgentRunner(
            profile: try #require(AgentProfile.builtinWorkers.first), occupancy: ScreenOccupancy(), model: Model([say("x")]),
            tools: WorkerAgentPoolTests.Tools(), sensors: WorkerAgentPoolTests.Screen(), approvals: TaskCardApprover(),
            permissions: PermissionState(), frontmostBundleID: { nil }, landing: { $0 }, sessions: sessions)
        #expect(await runner.canResume(main.id, taskID: "t1") == false)
        let task = WorkerTask(taskID: "t1", kind: "desktop", instruction: "x", triggerSeq: 1, rootSeq: 1, round: 2,
                              resumes: main.id)
        let result = await runner.run(task) { _ in }
        guard case .failed = result.outcome else { return #expect(Bool(false), "该失败") }
        #expect(sessions.store.get(main.id) != nil)
    }

    @Test("做完、会话还没收起时到的捎话:不丢,接着开下一轮")
    func beforeRetire() async throws {
        let gate = Gate()
        let model = Model([say("一"), say("二")])
        let rig = try await rig(model, gate)
        gate.at(.beforeRetire) { await Self.deliveredNotice($0, "慢了一步") }
        await dispatch(rig)
        try await finished(rig, round: 2)
        #expect(history(model).contains("慢了一步"))
    }

    @Test("派活后会话还没打开就捎话:这一轮就读到,不另开一轮")
    func beforeFirstSession() async throws {
        let gate = Gate()
        let model = Model([say("一"), say("二")])
        let rig = try await rig(model, gate)
        gate.at(.beforeSession) {
            await Self.deliveredNotice($0, "头一句")
            await Self.deliveredNotice($0, "第二句")
        }
        await dispatch(rig)
        try await finished(rig, round: 1)
        let text = history(model)
        let first = try #require(text.range(of: "头一句")), second = try #require(text.range(of: "第二句"))
        #expect(first.lowerBound < second.lowerBound)
        #expect(rig.board.card(taskID: "t1")?.noticesRead == 2)
    }

    @Test("结束的任务连发两条:只开一轮,两条都看得到")
    func twoNoticesOneRound() async throws {
        let gate = Gate()
        let model = Model([say("一"), say("二"), say("三")])
        let rig = try await rig(model, gate)
        await dispatch(rig)
        try await finished(rig, round: 1)
        gate.at(.beforeSession, nth: 2) { await Self.deliveredNotice($0, "第二句") }
        await Self.notice(rig, "头一句")
        try await finished(rig, round: 2)
        #expect(history(model).contains("头一句") && history(model).contains("第二句"))
        #expect(rig.board.card(taskID: "t1")?.round == 2)
        #expect(model.requests.count <= 3)
    }

    @Test("会话开不了:开工前到的话回「没送到」")
    func sessionGone() async throws {
        let gate = Gate()
        let model = Model([say("一"), say("二")])
        let root = TestTempRoot.url.appendingPathComponent("task-timing-\(UUID().uuidString)")
        let rig = try await rig(model, gate, root: root)
        await dispatch(rig)
        try await finished(rig, round: 1)
        gate.at(.beforeSession, nth: 2) {
            try? FileManager.default.removeItem(at: root)
            await Self.deliveredNotice($0, "赶上了吗")
        }
        await Self.notice(rig, "再来")
        try await finished(rig, round: 2)
        #expect(rig.board.card(taskID: "t1")?.column == .failed)
        try await rig.until { !undelivered(rig).isEmpty }
        #expect(undelivered(rig).contains { $0.contains("打不开") })
    }

    @Test("收尾时用户在卡上点了停止:捎话不再把它叫起来")
    func cardStopWins() async throws {
        let gate = Gate()
        let model = Model([say("一"), say("二")])
        let rig = try await rig(model, gate)
        gate.at(.beforeRetire) {
            await Self.deliveredNotice($0, "慢了一步")
            $0.pool.stopFromCard(taskID: "t1")
        }
        await dispatch(rig)
        try await finished(rig, round: 1)
        try await rig.until { !undelivered(rig).isEmpty }
        #expect(undelivered(rig).first?.contains("停止") == true)
        #expect(rig.board.card(taskID: "t1")?.round == 1 && model.requests.count == 1)
    }

    @Test("核对旧会话时来了停止(卡上的、主 Agent 的):不重开,捎话回「没送到」", arguments: [true, false])
    func stopWhileChecking(fromCard: Bool) async throws {
        let gate = Gate()
        let model = Model([say("一"), say("二")])
        let rig = try await rig(model, gate)
        await dispatch(rig)
        try await finished(rig, round: 1)
        gate.at(.beforeResumeCheck) { rig in
            if fromCard { return rig.pool.stopFromCard(taskID: "t1") }
            Task { await Self.send(rig, "task.desktop.stop") }
            _ = await TestWaits.untilOnMain { Self.handled(rig, "task.desktop.stop") == 1 }
        }
        await Self.notice(rig, "再来")
        try await rig.until { !undelivered(rig).isEmpty }
        await rig.pool.drainEmits()
        // 主 Agent 的停止算送到:只有捎话那一条没送到
        #expect(undelivered(rig).count == 1 && undelivered(rig).first?.contains("已被停止") == true)
        #expect(rig.board.card(taskID: "t1")?.round == 1 && model.requests.count == 1)
    }
}
