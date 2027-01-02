import Foundation
import RemoteBridgeProto
import Testing
import TestWaits
@testable import EventCore
@testable import Session
@testable import Vela

/// 「定时开的那一串事情做完了」→ 推一条(ADR-0061):定时根的做完推、人插话 / 被停 / 别的根不推、
/// 链上还有在跑的任务先不推、没收好写「没做成」、正文去排版记号并截断、首行行号怎么取
@Suite(.timeLimit(.minutes(5)))
@MainActor
struct SchedulePushCoordinatorTests {
    private final class Recorder {
        var pushes: [Vela_Remote_V1_Push] = []
    }

    /// 造一个协调器:`chains` 按根序号给这条链上的事件,`running` 是还在跑的任务号,编号按 `ids` 依次发
    private func make(chains: [Int: [SubscriberEvent]] = [:], running: Set<String> = [], ids: [String] = ["p-1", "p-2"])
        -> (SchedulePushCoordinator, Recorder) {
        let recorder = Recorder()
        var left = ids
        let coordinator = SchedulePushCoordinator(
            eventsUnderRoot: { chains[$0] ?? [] },
            unfinished: { running.contains($0) },
            push: { recorder.pushes.append($0) },
            now: { Date(timeIntervalSince1970: 1_700_000_000) },
            newID: { left.isEmpty ? "p-x" : left.removeFirst() })
        return (coordinator, recorder)
    }

    /// 定时那条事件(自己是根)与它链上派活的那条
    private static func scheduleChain(running: String? = nil) -> [SubscriberEvent] {
        var chain = [event("e7", "schedule.morning", subject: nil, summary: "早报", seq: 7, root: 7)]
        if let running { chain.append(event("\(running):dispatch", "task.desktop", subject: running, summary: "", seq: 9, root: 7)) }
        return chain
    }

    private static func event(_ id: String, _ type: String, subject: String?, summary: String, seq: Int, root: Int) -> SubscriberEvent {
        SubscriberEvent(SourceEvent(id: id, type: type, subject: subject, summary: summary, body: .object([:])),
                        source: "test", seq: seq, recordedAt: 0, hops: seq == root ? 0 : 1, rootSeq: root)
    }

    /// 一轮收尾:根是定时的、正常收尾
    private static func end(roots: [InputRoot] = [InputRoot(type: "schedule.morning", seq: 7)], answeredPerson: Bool = false,
                            ending: ChatFeed.Ending = .done, reason: String? = nil, reply: String = "今天三件事") -> MainTurnEnd {
        MainTurnEnd(inputs: roots.map { "event:\($0.seq)" }, roots: roots, answeredPerson: answeredPerson,
                    ending: ending, reason: reason, reply: reply)
    }

    private func settled(_ body: @MainActor () -> Bool) async -> Bool {
        await TestWaits.untilOnMain(body)
    }

    // MARK: -

    @Test("定时开的一轮做完了:推一条,标题取定时项的标题,正文是回复的开头,带首行行号与收尾时刻")
    func doneTurnPushes() async throws {
        let (coordinator, recorder) = make(chains: [7: Self.scheduleChain()])
        coordinator.handle(Self.end(), turnRowID: 12)
        #expect(await settled { recorder.pushes.count == 1 })
        let push = try #require(recorder.pushes.first)
        #expect(push.pushID == "p-1")
        #expect(push.kind == .scheduleDone)
        #expect(push.title == "定时「早报」做完了")
        #expect(push.body == "今天三件事")
        #expect(push.turnRowID == 12)
        #expect(push.finishedAtMs == 1_700_000_000_000)
    }

    @Test("直通给干活 Agent 的定时:它还在做时中途捎话叫起的那一轮不推")
    func directTaskDefersThePush() async throws {
        // 直通套出来的派活事件,编号就是任务号,不带 `:dispatch`
        let chain = Self.scheduleChain() + [Self.event("ev-7-desktop", "task.desktop", subject: "ev-7-desktop", summary: "早报", seq: 8, root: 7)]
        let (coordinator, recorder) = make(chains: [7: chain], running: ["ev-7-desktop"])
        coordinator.handle(Self.end(reply: "收到进展"), turnRowID: 12)
        #expect(await Self.quiet())
        #expect(recorder.pushes.isEmpty)
    }

    @Test("人插了话的、被人停掉的、根不是定时的:都不推")
    func personStoppedOrOtherRootsPushNothing() async throws {
        let (coordinator, recorder) = make(chains: [7: Self.scheduleChain(), 3: [Self.event("w", "webhook.ci", subject: nil, summary: "ci", seq: 3, root: 3)]])
        coordinator.handle(Self.end(answeredPerson: true), turnRowID: 1)
        coordinator.handle(Self.end(ending: .interrupted, reason: "打断"), turnRowID: 1)
        coordinator.handle(Self.end(roots: [InputRoot(type: "webhook.ci", seq: 3)]), turnRowID: 1)
        // 等那一轮的查询走完(它不该推),再看一条都没推
        #expect(await Self.quiet())
        #expect(recorder.pushes.isEmpty)
    }

    @Test("链上还有在跑的任务:这一轮不推;任务都结束了那一轮才推(结果回来那一轮的根仍是定时)")
    func runningTaskDefersThePush() async throws {
        let running = make(chains: [7: Self.scheduleChain(running: "t-1")], running: ["t-1"])
        running.0.handle(Self.end(reply: "已派活"), turnRowID: 12)
        #expect(await Self.quiet())
        #expect(running.1.pushes.isEmpty)

        // 结果回来那一轮:输入标的是「任务结果」,根还是那条定时;链上的任务已经结束
        let finished = make(chains: [7: Self.scheduleChain(running: "t-1")], running: [])
        finished.0.handle(Self.end(reply: "周报写好了"), turnRowID: 20)
        #expect(await settled { finished.1.pushes.count == 1 })
        #expect(finished.1.pushes.first?.body == "周报写好了")
        #expect(finished.1.pushes.first?.turnRowID == 20)
    }

    @Test("没收好的写「没做成」,正文是原因;读不出定时项的标题时叫「定时的事」")
    func failedTurnPushesFailure() async throws {
        let (coordinator, recorder) = make() // 按根查不到:标题退回通称
        coordinator.handle(Self.end(ending: .failed, reason: "大脑出错:模型没答"), turnRowID: 0)
        #expect(await settled { recorder.pushes.count == 1 })
        let push = try #require(recorder.pushes.first)
        #expect(push.kind == .scheduleFailed)
        #expect(push.title == "定时「\(SchedulePushCoordinator.fallbackTitle)」没做成")
        #expect(push.body == "大脑出错:模型没答")
        #expect(push.turnRowID == 0)
    }

    @Test("正文:去掉排版记号(粗体、行内代码、链接只留文字、标题与列表记号),空白并成一处,超长截到 300 字加省略号")
    func excerptStripsMarkdown() {
        #expect(SchedulePushCoordinator.excerpt("## 今天\n\n**三件事**:`a` 与 [链接](http://x)\n- 一\n- 二") == "今天 三件事:a 与 链接 一 二")
        let long = String(repeating: "字", count: 301)
        let cut = SchedulePushCoordinator.excerpt(long)
        #expect(cut.count == SchedulePushCoordinator.bodyLimit + 1 && cut.hasSuffix("…"))
    }

    @Test("首行行号:列表里最后一条读了的事件标签;没读走的(标着未处理)不算;没有是 0")
    func turnRowIDFromMessages() {
        func label(_ id: Int, mark: ChatFeed.InputMark? = nil) -> ChatFeed.Message {
            ChatFeed.Message(id: id, kind: .eventLabel("定时 · 早报", .schedule), mark: mark)
        }
        let reply = ChatFeed.Message(id: 13, kind: .assistant("好"), mark: nil)
        #expect(SchedulePushCoordinator.turnRowID(in: []) == 0)
        #expect(SchedulePushCoordinator.turnRowID(in: [label(12), reply]) == 12)
        #expect(SchedulePushCoordinator.turnRowID(in: [label(12), reply, label(30, mark: .unprocessed)]) == 0)
        #expect(SchedulePushCoordinator.turnRowID(in: [label(12), reply, label(30, mark: .pending)]) == 0)
    }

    /// 等一小会儿让不推的那条查询走完
    private static func quiet() async -> Bool {
        try? await Task.sleep(for: .milliseconds(50))
        return true
    }
}
