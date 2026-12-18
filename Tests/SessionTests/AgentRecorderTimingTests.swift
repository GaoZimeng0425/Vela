import Foundation
import Testing
import AgentCore
@testable import Session

/// 并发下的会话记录计时(ADR-0026 第 7 节):一步同时跑几个调用时,各调用按各自的 id 计时,
/// 执行耗时扣掉各自的等放行时长;顺序执行时数值与按一个变量记法逐字相同。
/// 走真实时钟(经「执行中」播报驱动,与循环同一条路)。睡眠实际睡了多久由机器定:机器一忙,80ms 的睡眠会拖长,
/// 写死的窗口会被撑破(2026-12-18 这两条在合并门禁里红过)。所以测试自己量出执行持续了多久,再拿记录值对账
@MainActor
@Suite("会话记录计时:按调用各记各的", .timeLimit(.minutes(1)))
struct AgentRecorderTimingTests {
    /// 记录值与「量到的时长 − 等放行时长」最多差这么多:两次读钟之间隔着几跳事件派发
    private static let tolerance = 15

    private static func milliseconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds) * 1000 + Int(duration.components.attoseconds) / 1_000_000_000_000_000
    }

    private func makeRecorder() async throws -> (recorder: AgentRecorder, events: LoopEvents, journal: SessionJournal, id: String) {
        let journal = tempLedgerJournal("recorder-timing-\(UUID().uuidString)")
        let tape = await journal.open(.init(kind: .task, model: "m"))
        let recorder = AgentRecorder(tape: tape, model: "m", started: .now)
        let events = LoopEvents()
        recorder.register(on: events)
        return (recorder, events, journal, tape.id)
    }

    private func readResults(_ journal: SessionJournal, _ id: String) throws -> [(callID: String, ms: Int?)] {
        try SessionJournal.readLines(journal.fileURL(for: id)).compactMap { line in
            guard case .item(let record) = line.entry, case .toolResult(let callID, _, _) = record.item else { return nil }
            return (callID, record.ms)
        }
    }

    private func appended(_ callID: String, seq: Int) -> Appended {
        Appended(entry: LedgerEntry(seq: seq, kind: .item(.toolResult(callID: callID, name: "look", result: .success("看到了")), .append)))
    }

    @Test("顺序执行:耗时 = 执行时长 − 等放行时长(等放行的 40ms 被扣掉)")
    func sequentialDeductsApprovalWait() async throws {
        let (recorder, events, journal, id) = try await makeRecorder()
        defer { try? FileManager.default.removeItem(at: journal.directory) }
        try await events.emit(Thinking(step: 1))
        try await events.emit(Executing(step: 1, call: ToolCall(id: "c1", name: "run_script")))
        let executionStarted = ContinuousClock.now
        try await Task.sleep(for: .milliseconds(80))
        await recorder.gate(GateDecision(callID: "c1", tool: "run_script", ruleID: nil, reason: "执行命令?",
                                         outcome: .approved, waitMs: 40))
        let executionEnded = ContinuousClock.now
        try await events.emit(appended("c1", seq: 1))
        let results = try readResults(journal, id)
        #expect(results.count == 1)
        // 执行时长扣掉 40ms 等放行:不扣的话差出去的就是这 40ms
        let ms = try #require(results[0].ms)
        let elapsedMs = Self.milliseconds(executionStarted.duration(to: executionEnded))
        #expect(abs(ms - (elapsedMs - 40)) <= Self.tolerance)
    }

    @Test("同时跑两个调用:各记各的,一个的等放行不扣到另一个头上;先后完成各落各的")
    func concurrentCallsTimeIndependently() async throws {
        let (recorder, events, journal, id) = try await makeRecorder()
        defer { try? FileManager.default.removeItem(at: journal.directory) }
        try await events.emit(Executing(step: 1, call: ToolCall(id: "a", name: "read_image")))
        try await events.emit(Executing(step: 1, call: ToolCall(id: "b", name: "read_image")))
        let executionStarted = ContinuousClock.now
        try await Task.sleep(for: .milliseconds(80))
        // a 等了放行(60ms),b 没等;a 先落,b 再跑 80ms 后落
        await recorder.gate(GateDecision(callID: "a", tool: "read_image", ruleID: nil, reason: "读图?",
                                         outcome: .approved, waitMs: 60))
        let aEnded = ContinuousClock.now
        try await events.emit(appended("a", seq: 1))
        try await Task.sleep(for: .milliseconds(80))
        let bEnded = ContinuousClock.now
        try await events.emit(appended("b", seq: 2))
        let results = try readResults(journal, id)
        #expect(results.map(\.callID) == ["a", "b"])
        let a = try #require(results.first { $0.callID == "a" }.flatMap(\.ms))
        let b = try #require(results.first { $0.callID == "b" }.flatMap(\.ms))
        // a = 到它落下为止的时长扣掉自己的 60ms;b = 从头到它落下的整段,没有被 a 的等放行扣到
        // (按一个变量记的旧法,b 会被扣成「整段 − 60」)
        let untilA = Self.milliseconds(executionStarted.duration(to: aEnded))
        let untilB = Self.milliseconds(executionStarted.duration(to: bEnded))
        #expect(abs(a - (untilA - 60)) <= Self.tolerance)
        #expect(abs(b - untilB) <= Self.tolerance)
    }

    @Test("未执行的(补配对)没有执行耗时")
    func unexecutedHasNoDuration() async throws {
        let (recorder, events, journal, id) = try await makeRecorder()
        defer { try? FileManager.default.removeItem(at: journal.directory) }
        try await events.emit(Executing(step: 1, call: ToolCall(id: "c1", name: "look")))
        // c1 没执行就收尾,补的是别的调用(zz)的结果:没有对上的「执行中」,就没有耗时
        try await events.emit(appended("zz", seq: 1))
        let results = try readResults(journal, id)
        #expect(results.map(\.ms) == [nil])
    }
}
