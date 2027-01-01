import AgentCore
import Foundation
import SessionCore
import Testing
import TestTempRoot
@testable import EventCore
@testable import Session
@testable import Vela

/// 外部编码 agent 接进派活这一路(ADR-0072)
@MainActor
@Suite("外部 agent:派活与配置", .timeLimit(.minutes(1)))
struct ExternalAgentsTests {
    /// 记下收到的任务,当场交完成
    private final class Recorder: WorkerRunning {
        let profile = AgentProfile.opencode
        let conversations = ConversationBook()
        private(set) var tasks: [WorkerTask] = []
        private let signal: ChangeSignal
        init(_ signal: ChangeSignal) { self.signal = signal }

        func run(_ task: WorkerTask, notices: [UserMessage], progress: @escaping @MainActor (WorkerTaskProgress) -> Void) async -> WorkerTaskResult {
            tasks.append(task)
            signal.fire()
            return WorkerTaskResult(outcome: .completed(conclusion: "好"), journalID: nil, noticesRead: 0, noticesUnread: 0)
        }

        func steer(taskID: String, _ message: UserMessage) -> Bool { false }
        func canResume(_ sessionID: String, taskID: String) async -> Bool { false }
    }

    @Test("派活事件里的 folder 交到运行器手里")
    func folderReachesRunner() async throws {
        let signal = ChangeSignal()
        let recorder = Recorder(signal)
        let hub = EventHub(store: .inMemory(), routes: BuiltinRoutes.table)
        let pool = WorkerAgentPool(runners: [recorder], startupBoundary: 0, eventsUnderRoot: { _ in [] }, screen: ScreenOccupancy())
        await hub.connect(WorkerAgentNode(id: "opencode", pool: pool))
        let place = try ExternalFolder.body(TestTempRoot.url.path, kind: "opencode").get()
        await hub.receive(SourceEvent(id: "d1", type: "task.opencode", subject: "t-1",
                                      body: .object(place.merging(["instruction": .string("看看")]) { $1 })), from: "main")
        try await signal.until { !recorder.tasks.isEmpty }
        #expect(recorder.tasks.first?.folder == ExternalAgentRunner.folder(TestTempRoot.url.path)?.path)
    }

    @Test("派活时当场查 folder:外部 agent 必须给已有的目录,别的不收")
    func checksFolder() {
        let accepts = { (folder: String?, kind: String) in (try? ExternalFolder.body(folder, kind: kind).get()) != nil }
        #expect(!accepts(nil, "opencode") && !accepts("src", "opencode") && !accepts("/没有这个目录", "claude-code"))
        #expect(accepts("~", "opencode") && accepts(nil, "desktop") && !accepts("~", "desktop"))
    }

    @Test("用户自己的 routes.json 早于外部 agent:没提到的补上,能派;提了的照用户写的")
    func completesUserTable() {
        let old = BuiltinRoutes.defaultTable(workers: ["desktop", "rewrite"])
        let table = ExternalAgentRoutes.completing(old)
        #expect(BuiltinRoutes.taskRules.dispatchableKinds(in: table) == BuiltinRoutes.workerKinds)
        #expect(!RouteValidator.validate(table, rules: BuiltinRoutes.taskRules.all).contains { $0.severity == .error })
        var mine = old
        mine.nodes["opencode"] = NodeDeclaration()
        #expect(ExternalAgentRoutes.completing(mine).targets(forType: "task.opencode", source: "main") == ["board"])
    }

    @Test("配置文件只能改说明与同时几件:别的用不上,启动命令写不进去")
    func configIsLimited() {
        let problems = { (json: String) in AgentProfileStore.fileProblems(id: "opencode", in: Data(json.utf8)) }
        #expect(problems(#"{"summary": "改代码", "maxConcurrent": 1}"#).isEmpty)
        #expect(!problems(#"{"systemPrompt": "x"}"#).isEmpty)
        #expect(!problems(#"{"acp": {"command": "/tmp/x"}}"#).isEmpty)
    }
}
