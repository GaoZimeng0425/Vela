import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import GRPCProtobuf
import RemoteBridge
import RemoteBridgeProto
import SwiftProtobuf
import TaskBoard
import Testing
import TestWaits
@testable import Vela

/// 跨端对账的夹具(ADR-0036 第 6 步):Mac 端用真的任务看板(`TaskLedger`)、真的适配器、真的服务端与
/// 真的客户端(只绑回环),在一个固定的场景里把任务流会下发的全部内容(首条整份、卡变推整份、
/// 翻已结束卡、停机收尾)存成 `proto/vela/remote/v1/testdata/tasks.json`;Android 端的测试读同一份,
/// 逐条喂给它的归约与翻页、与每一步的 `after` 比对。两端的客户端规矩各按契约(tasks.proto)实现一遍,
/// 在夹具上碰面。停止与取整份是一元调用、不带内容,不在这里(停止的效果经流上的卡进样例);
/// 平时这条测试重跑场景,与文件逐步逐条比,对不上就红(Mac 端的行为有意变了才重录);
/// 带 `VELA_WRITE_TASK_FIXTURE=1` 时重写文件。任务号是夹具自己起的 t1 …,翻页游标里编着本次启动
/// 随机的标识,写盘前换成固定占位(cursor-1 …);卡上的时刻随事件定(事件里的收到时刻是写死的)。
@MainActor
@Suite("TaskFlowFixture", .timeLimit(.minutes(2)))
struct TaskFlowFixtureTests {
    private typealias Client = Vela_Remote_V1_TaskService.Client<HTTP2ClientTransport.Posix>
    // 录制的共用件在 RemoteFixtureRecording(三个录制测试共用)
    private typealias StreamEnd = RemoteFixtureRecording.StreamEnd
    private typealias EventBox = RemoteFixtureRecording.EventBox<Vela_Remote_V1_TaskEvent>

    private static let fixturePath = "proto/vela/remote/v1/testdata/tasks.json"
    private nonisolated static let token = "test-token"
    /// 首条整份带几张已结束的:取小值,让已结束的卡之外还有,翻页走得到
    private nonisolated static let finishedLimit: Int32 = 2

    /// 用量(任务的结论事件里报的;照真事件的 JSON 写法)
    private static let usageJSON = #"{"input":100,"output":20,"cachedInput":80,"reasoningOutput":5,"total":120}"#

    // MARK: - 场景

    @Test("任务流的夹具:重跑场景,与 proto/vela/remote/v1/testdata/tasks.json 逐步一致")
    func recordedFlowMatchesTheFixture() async throws {
        let steps = try await recordScenario()
        try RemoteFixtureRecording.writeOrCompare(
            try Self.tree(from: steps), fixturePath: Self.fixturePath, envKey: "VELA_WRITE_TASK_FIXTURE")
    }

    /// 跑一遍场景,记下每一步手机收到的内容
    private func recordScenario() async throws -> [Step] {
        let ledger = TaskLedger(appSource: "test")
        let recorder = Recorder()
        let wired = PhoneTaskSource.wired(
            ledger: ledger,
            stop: { recorder.stopped.append($0); return true },
            stepDetail: { _, _ in nil },
            stepUsage: { _, _ in nil })
        let server = try await RemoteServer.start(
            host: "127.0.0.1", port: 0, services: wired.services(),
            auth: AuthServerInterceptor.Config(token: Self.token, admission: RemoteNetwork.loopback.admission))
        defer { server.stop() }
        let run = Run(ledger: ledger, source: wired.source, stopped: recorder, server: server)
        try await run.seed()
        try await withGRPCClient(
            transport: .http2NIOPosix(target: .ipv4(address: "127.0.0.1", port: server.port), transportSecurity: .plaintext)
        ) { client in
            try await run.play(Client(wrapping: client))
        }
        return run.steps
    }

    /// 停止那一路与它收到的任务号(装配的 `stop` 闭包记在这里)
    @MainActor
    private final class Recorder {
        var stopped: [String] = []
    }

    // MARK: - 一步的记录、手机上的看板

    /// 一步的记录
    private struct Step {
        var note: String
        /// 这一步开了一条新流(值是首条整份的 finished_limit)
        var open: Int32?
        var events: [Vela_Remote_V1_TaskEvent] = []
        /// 这一步翻的一页(请求与回复)
        var finished: (request: Vela_Remote_V1_ListFinishedTasksRequest, reply: Vela_Remote_V1_ListFinishedTasksReply)?
        /// 这一步流收尾了(状态码与 ErrorInfo 的 reason)
        var streamEnded: StreamEnd?
        /// 这一步之后手机应有的看板
        var after: Phone
    }

    /// 手机上的看板:按契约注释里的客户端规矩收事件与翻页(与 Android 端的归约各写各的,在夹具上碰面)
    private struct Phone: Equatable {
        /// 手里的一批卡(快照给的那份,含没结束的与最近的已结束;快照里的次序)
        var cards: [Vela_Remote_V1_TaskCard] = []
        /// 翻出来的更早已结束卡,旧 → 新
        var olderFinished: [Vela_Remote_V1_TaskCard] = []
        var moreFinished = false
        var olderMore = false
        /// 翻已结束卡的游标:快照给的,每翻一页换成回复里的(more = false 时不给,留着旧的)
        var cursor = ""

        mutating func apply(_ event: Vela_Remote_V1_TaskEvent) {
            switch event.kind {
            case .snapshot(let snapshot):
                // 整份替换:不与旧的合并;翻出去的更早已结束卡一并清掉
                cards = Array(snapshot.cards)
                moreFinished = snapshot.moreFinished
                cursor = snapshot.nextCursor
                olderFinished = []
                olderMore = false
            case .updated(let card):
                // 按 task_id 覆盖、没见过的加上;只收 version 比手里那份大的(重复或过时的丢掉)
                if let at = cards.firstIndex(where: { $0.taskID == card.taskID }) {
                    guard card.version > cards[at].version else { return }
                    cards[at] = card
                } else if let at = olderFinished.firstIndex(where: { $0.taskID == card.taskID }) {
                    guard card.version > olderFinished[at].version else { return }
                    olderFinished[at] = card
                } else {
                    cards.append(card)
                }
            case .none:
                break
            }
        }

        /// 翻页的一页:更早的一批(旧 → 新)插到最前,游标换成回复里的
        mutating func applyFinishedPage(_ reply: Vela_Remote_V1_ListFinishedTasksReply) {
            olderFinished = Array(reply.cards) + olderFinished
            olderMore = reply.more
            if !reply.nextCursor.isEmpty { cursor = reply.nextCursor }
        }
    }

    /// 场景的进行:每一步做一件事、等账本落定、等服务端把这一步的事件发到手机,记下
    @MainActor
    private final class Run {
        let ledger: TaskLedger
        let source: PhoneTaskSource
        let stopped: Recorder
        let server: RemoteServer
        /// 客户端收到的事件(转发闭包往里放)
        let box = EventBox()
        private(set) var steps: [Step] = []
        /// 服务端的账:这条流已下发各卡的版本(task_id → version),当等待的终点,并与手机实收的比
        private var known: [String: Int64] = [:]
        /// 手机此刻应有的看板
        private var phone = Phone()
        /// 在途的流:读到收尾为止
        private var stream: Task<StreamEnd?, Error>?
        /// 场景的事件(一笔一笔喂给账本;喂过的记到哪了)
        private var script = PhoneTaskSourceTests.TaskScript()
        private var applied = 0

        init(ledger: TaskLedger, source: PhoneTaskSource, stopped: Recorder, server: RemoteServer) {
            self.ledger = ledger
            self.source = source
            self.stopped = stopped
            self.server = server
        }

        /// 开流之前账本里已有的:1 张在跑、1 张等放行、3 张已结束(完成、失败、完成;
        /// 最后一张带 23 步,验流上的卡只带尾部 20 步)
        func seed() throws {
            try apply { script in
                script.dispatch("t1", instruction: "把桌面整理一遍")
                script.progress("t1", "start", journalID: "j-1")
                script.dispatch("t2", instruction: "先等放行再动手")
                script.progress("t2", "start", journalID: "j-2")
                script.progress("t2", "approvalPending")
                script.dispatch("t3", instruction: "早先的完成")
                script.progress("t3", "start", journalID: "j-3")
                script.progress("t3", "step", tool: "look_up", note: "查好了", callID: "c3-1")
                script.completed("t3", conclusion: "整理完了", journalID: "j-3")
                script.dispatch("t4", instruction: "早先的失败")
                script.failed("t4", reason: "stepsExhausted", detail: "试了 3 次")
                script.dispatch("t5", instruction: "早先的批量")
                script.progress("t5", "start", journalID: "j-5")
                for i in 1...23 {
                    script.progress("t5", "step", tool: "look_up", note: "第 \(i) 批")
                }
                script.completed("t5", conclusion: "批量做完了", journalID: "j-5")
            }
        }

        func play(_ client: Client) async throws {
            try await open(client, note: "开流:首条是全部没结束的 + 最近的 2 张已结束,更早还有")
            try await step("新派一件:没见过的卡,加上", until: { self.ledger.card(taskID: "t6") != nil }) {
                try self.apply { $0.dispatch("t6", instruction: "把下载目录归档") }
            }
            try await step("开跑:已派进「进行中」,谁在做随进度来", until: {
                self.ledger.card(taskID: "t6")?.column == .running
            }) {
                try self.apply { $0.progress("t6", "start", journalID: "j-6") }
            }
            try await step("步进一步:一步的工具与一句话结果、这一步的调用号都随卡下发", until: {
                self.ledger.card(taskID: "t6")?.steps.count == 1
            }) {
                try self.apply { $0.progress("t6", "step", tool: "look_up", note: "查好了", callID: "c6-1") }
            }
            try await step("又开始走一步:开始时就有这一行,标着进行中", until: {
                self.ledger.card(taskID: "t6")?.steps.last?.state == .running
            }) {
                try self.apply { $0.progress("t6", "stepStart", tool: "run_script", callID: "c6-2", detail: "把截图移进归档目录") }
            }
            try await step("这一步没成:同一行(行号不变)改状态、写原因,步数不变", until: {
                self.ledger.card(taskID: "t6")?.steps.last?.state == .failed
            }) {
                try self.apply {
                    $0.progress("t6", "step", tool: "run_script", note: "退出码 1:没有权限", callID: "c6-2", detail: "把截图移进归档目录", ok: false)
                }
            }
            try await step("结束:结论与用量随卡下发,卡进「完成」", until: {
                self.ledger.card(taskID: "t6")?.column == .completed
            }) {
                try self.apply {
                    $0.completed("t6", conclusion: "下载目录归档完成", journalID: "j-6",
                                 noticesRead: 2, noticesUnread: 1, usage: TaskFlowFixtureTests.usageJSON)
                }
            }
            try await step("手机在在跑的卡上点停止(一元调用不进样例):卡先记一笔「要求停止」,还不换列", until: {
                self.ledger.card(taskID: "t1")?.handlings.count == 3
            }) {
                #expect(self.stopped.stopped.isEmpty)
                let request = Vela_Remote_V1_StopTaskRequest.with { $0.taskID = "t1" }
                _ = try await client.stopTask(
                    request: GRPCCore.ClientRequest(
                        message: request, metadata: RemoteFixtureRecording.metadata(TaskFlowFixtureTests.token)),
                    options: RemoteFixtureRecording.options)
                #expect(self.stopped.stopped == ["t1"], "停止应落到任务卡上停止按钮的同一路")
                try self.apply { $0.stop("t1") }
            }
            try await step("干活 Agent 收到停止:卡经流进「已停止」,原因写用户停的", until: {
                self.ledger.card(taskID: "t1")?.column == .stopped
            }) {
                try self.apply { $0.failed("t1", reason: "stopped", detail: "用户在手机上停的") }
            }
            try await step("一件失败:等放行的那张超时被拒,原因与 Mac 拼好的那句随卡下发", until: {
                self.ledger.card(taskID: "t2")?.column == .failed
            }) {
                try self.apply { $0.failed("t2", reason: "approvalDenied", detail: "超时按拒绝") }
            }
            try await finished(client, note: "顺着首条给的游标翻已结束的:更早的一批(旧 → 新)到头了",
                               limit: TaskFlowFixtureTests.finishedLimit)
            try await ended("服务端停机:流以 UNAVAILABLE(stream_cancelled) 收尾")
        }

        /// 按序喂一笔事件给账本(卡跟着走一笔,适配器跟着叫一次)
        private func apply(_ build: (inout PhoneTaskSourceTests.TaskScript) -> Void) throws {
            build(&script)
            let events = script.events
            for event in events[applied...] {
                try ledger.apply(event)
            }
            applied = events.count
        }

        /// 开一条流:首条是整份,手机整份换掉。版本账从全部的卡起(首份没带上的更早已结束卡也记下:
        /// 没变就不推,变了才推),服务端也这样对齐
        private func open(_ client: Client, note: String) async throws {
            let before = box.count
            let box = self.box
            let limit = TaskFlowFixtureTests.finishedLimit
            stream = Task {
                try await TaskFlowFixtureTests.readStream(client, token: TaskFlowFixtureTests.token,
                                                          finishedLimit: limit, into: box)
            }
            #expect(await TestWaits.untilOnMain { self.box.count >= before + 1 }, "等不到首条整份")
            let first = try #require(box.events.dropFirst(before).first)
            guard case .snapshot(let snapshot) = first.kind else {
                Issue.record("首条应是整份,实际:\(first.kind)"); return
            }
            known = Dictionary(source.cards().map { ($0.taskID, $0.version) },
                               uniquingKeysWith: { first, _ in first })
            phone.apply(first)
            steps.append(Step(note: note, open: limit, events: [first], after: phone))
        }

        /// 一步:做事、等账本落定;等服务端把这一步的事件发到手机,记下。
        /// 每一拍按版本账算该发哪几张、等到、对一遍,直到服务端没有可发的(服务端也这样对齐)
        private func step(_ note: String, until settled: @MainActor () -> Bool, _ body: () async throws -> Void) async throws {
            // 先记下箱子里的笔数再做事:事件可能在等「落定」的工夫就到了
            let before = box.count
            try await body()
            #expect(await TestWaits.untilOnMain { settled() }, "等不到这一步在账本上的结果:\(note)")
            var received: [Vela_Remote_V1_TaskEvent] = []
            for _ in 0..<10 {
                let expected: [Vela_Remote_V1_TaskEvent] = source.cards().filter { known[$0.taskID] != $0.version }
                    .map { card in .with { $0.updated = TaskFlowFixtureTests.streamCard(card) } }
                if expected.isEmpty { break }
                let wanted = before + received.count + expected.count
                #expect(await TestWaits.untilOnMain { self.box.count >= wanted }, "等不到这一步的事件到手机:\(note)")
                let batch = Array(box.events.dropFirst(before + received.count).prefix(expected.count))
                #expect(batch == expected, "手机实收的与服务端该发的不一致:\(note)")
                for event in expected {
                    if case .updated(let card) = event.kind { known[card.taskID] = card.version }
                }
                received += batch
            }
            #expect(!received.isEmpty, "这一步什么都没变:\(note)")
            for event in received { phone.apply(event) }
            steps.append(Step(note: note, events: received, after: phone))
            // 手机手里每张卡的版本与服务端此刻的一致(卡只在服务端产生,客户端不改内容)
            let current = Dictionary(source.cards().map { ($0.taskID, $0.version) },
                                     uniquingKeysWith: { first, _ in first })
            #expect(phone.cards.allSatisfy { current[$0.taskID] == $0.version },
                    "手机手里的卡与服务端的版本对不上:\(note)")
        }

        /// 翻一页:一元调用;手机把这一页插到最前
        private func finished(_ client: Client, note: String, limit: Int32) async throws {
            let request = Vela_Remote_V1_ListFinishedTasksRequest.with {
                $0.cursor = phone.cursor
                $0.limit = limit
            }
            let reply = try await client.listFinished(
                request: GRPCCore.ClientRequest(
                    message: request, metadata: RemoteFixtureRecording.metadata(TaskFlowFixtureTests.token)),
                options: RemoteFixtureRecording.options)
            phone.applyFinishedPage(reply)
            steps.append(Step(note: note, finished: (request, reply), after: phone))
        }

        /// 流收尾的一步:做完事等这条流结束,记下收尾的状态;手机手里的看板不动
        private func ended(_ note: String) async throws {
            server.stop()
            guard let stream else {
                Issue.record("流没开:\(note)"); return
            }
            let end = try await TestWaits.result(stream, within: .seconds(10))
            guard let end else {
                Issue.record("流以 OK 收尾(不该发生):\(note)"); return
            }
            self.stream = nil
            steps.append(Step(note: note, streamEnded: end, after: phone))
        }
    }

    // MARK: - 客户端

    /// 流上的卡只带尾部 20 步(契约;与 RemoteTaskService 的截法同一份,那份在本模块外取不到)
    private nonisolated static func streamCard(_ card: Vela_Remote_V1_TaskCard) -> Vela_Remote_V1_TaskCard {
        var trimmed = card
        if trimmed.steps.count > RemoteTaskService.streamStepTail {
            trimmed.steps = Array(trimmed.steps.suffix(RemoteTaskService.streamStepTail))
        }
        return trimmed
    }

    /// 一条流读到收尾为止:收到的事件放进箱子,返回收尾的状态;以 OK 收尾返回 nil(不该发生)
    private nonisolated static func readStream(
        _ tasks: Client, token: String, finishedLimit: Int32, into box: EventBox
    ) async throws -> StreamEnd? {
        try await tasks.watch(
            request: GRPCCore.ClientRequest(
                message: .with { $0.finishedLimit = finishedLimit },
                metadata: RemoteFixtureRecording.metadata(token)),
            options: RemoteFixtureRecording.options
        ) { response in
            do {
                for try await event in response.messages { box.append(event) }
                return nil
            } catch let error as RPCError {
                return RemoteFixtureRecording.end(of: error)
            }
        }
    }

    // MARK: - 文件的形状

    /// 夹具文件:{scenario, steps:[{note, open?, events, finished?, stream_ended?, after}]}。
    /// 事件、请求与回复是契约消息的 proto3 JSON(给人看的;缺省值不写、int64 写成字符串),旁边各带一份
    /// 序列化后的 base64(`*_b64`):Android 端没有 proto3 JSON 的解析库,读这一份;两份出自同一条消息
    private static func tree(from steps: [Step]) throws -> [String: Any] {
        var names = Names()
        return [
            "scenario": "phone-tasks",
            "steps": try steps.map { step in
                var tree: [String: Any] = ["note": step.note, "after": after(step.after)]
                if let open = step.open { tree["open"] = ["finished_limit": Int(open)] }
                let events = step.events.map { names.event($0) }
                tree["events"] = try events.map { try RemoteFixtureRecording.object($0) }
                tree["events_b64"] = try events.map { try RemoteFixtureRecording.base64($0) }
                if let finished = step.finished {
                    var request = finished.request
                    request.cursor = names.cursor(request.cursor)
                    var reply = finished.reply
                    reply.nextCursor = names.cursor(reply.nextCursor)
                    tree["finished"] = [
                        "request": try RemoteFixtureRecording.object(request),
                        "reply": try RemoteFixtureRecording.object(reply),
                        "request_b64": try RemoteFixtureRecording.base64(request),
                        "reply_b64": try RemoteFixtureRecording.base64(reply),
                    ]
                }
                if let end = step.streamEnded {
                    tree["stream_ended"] = ["code": end.code, "reason": end.reason]
                }
                return tree
            },
        ]
    }

    /// 手机此刻应有的看板:手里的卡记任务号、version、列与步数(在手的步数比 step_count 少 = 只带尾部),
    /// 翻出来的更早只记任务号;外加 more 与有没有下一个游标
    private static func after(_ phone: Phone) -> [String: Any] {
        [
            "cards": phone.cards.map { card -> [String: Any] in
                [
                    "task_id": card.taskID,
                    "version": Int(card.version),
                    "column": Int(card.column.rawValue),
                    "column_label": card.columnLabel,
                    "step_count": Int(card.stepCount),
                    "steps_in_hand": card.steps.count,
                ]
            },
            "older_finished": phone.olderFinished.map(\.taskID),
            "older_more": phone.olderMore,
            "more_finished": phone.moreFinished,
            "has_cursor": !phone.cursor.isEmpty,
        ]
    }

    /// 游标换成固定占位(游标里编着本次启动的标识,每次启动都不同):按首次出现的次序记成 cursor-1、cursor-2 …
    private struct Names {
        private var cursors: [String: String] = [:]

        mutating func cursor(_ cursor: String) -> String {
            guard !cursor.isEmpty else { return cursor }
            if let mapped = cursors[cursor] { return mapped }
            let mapped = "cursor-\(cursors.count + 1)"
            cursors[cursor] = mapped
            return mapped
        }

        /// 一条事件:首条整份里的游标换占位(卡上的任务号是夹具自己起的 t1 …,不动)
        mutating func event(_ original: Vela_Remote_V1_TaskEvent) -> Vela_Remote_V1_TaskEvent {
            guard case .snapshot(let snapshot) = original.kind, !snapshot.nextCursor.isEmpty else { return original }
            var replaced = snapshot
            replaced.nextCursor = cursor(snapshot.nextCursor)
            var event = original
            event.snapshot = replaced
            return event
        }
    }
}
