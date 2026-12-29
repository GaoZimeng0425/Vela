import Darwin
import Foundation
import Testing
import TestTempRoot
@testable import AgentCore
@testable import EventCore
@testable import Session
@testable import TaskBoard
@testable import Vela

/// 「始终允许」清单的落盘与校验(ADR-0025):写 600、带指纹;外部改动、权限过宽、属主不对、格式坏掉的整份不加载并提示。
@Suite("AlwaysAllowStore", .timeLimit(.minutes(1)))
struct AlwaysAllowStoreTests {
    private func sandbox() -> (dir: URL, url: URL, defaults: UserDefaults, suite: String) {
        let suite = "vela.test.always.\(UUID().uuidString)"
        let dir = TestTempRoot.url.appendingPathComponent("vela-always-\(UUID().uuidString)")
        let defaults = UserDefaults(suiteName: suite)!
        return (dir, dir.appendingPathComponent("always-allow.json"), defaults, suite)
    }

    private func clean(_ box: (dir: URL, url: URL, defaults: UserDefaults, suite: String)) {
        try? FileManager.default.removeItem(at: box.dir)
        box.defaults.removePersistentDomain(forName: box.suite)
    }

    /// 目录里改名留底的清单(文件名)
    private func rejectedCopies(in dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.hasPrefix("always-allow.rejected-") }
    }

    @Test("没有文件 = 空清单,没有问题;存盘 600、读回还原且去重排序")
    func saveAndLoad() throws {
        let box = sandbox()
        defer { clean(box) }
        let store = AlwaysAllowStore(url: box.url, defaults: box.defaults)
        #expect(store.load() == .init(rules: [], problem: nil))

        try store.save(["cmd-q", "script", "cmd-q"])
        var info = stat()
        #expect(stat(box.url.path, &info) == 0)
        #expect(Int(info.st_mode) & 0o777 == 0o600)
        #expect(store.load() == .init(rules: ["cmd-q", "script"], problem: nil))
    }

    @Test("文件被外部改过(和指纹对不上):整份不加载、改名留着、给提示;再启动没有原文件了")
    func tamperedRejectedAndSetAside() throws {
        let box = sandbox()
        defer { clean(box) }
        let store = AlwaysAllowStore(url: box.url, defaults: box.defaults)
        try store.save(["script"])

        // 外部进程往清单里多加了一条
        let forged = #"{"rules":["script","script-fetch"],"version":1}"#
        try forged.write(to: box.url, atomically: true, encoding: .utf8)
        chmod(box.url.path, 0o600)

        let loaded = store.load()
        #expect(loaded.rules.isEmpty)
        #expect(loaded.problem?.contains("没有加载") == true)
        #expect(!FileManager.default.fileExists(atPath: box.url.path))
        let files = try FileManager.default.contentsOfDirectory(atPath: box.dir.path)
        #expect(files.contains { $0.hasPrefix("always-allow.rejected-") && $0.hasSuffix(".json") })
        // 改名移走之后,下次启动按没有清单处理
        #expect(store.load() == .init(rules: [], problem: nil))
    }

    @Test("没有指纹(从别处拷来的清单):同样整份不加载并改名")
    func missingFingerprintRejected() throws {
        let box = sandbox()
        defer { clean(box) }
        let writer = AlwaysAllowStore(url: box.url, defaults: box.defaults)
        try writer.save(["cmd-q"])

        let freshSuite = "vela.test.always.\(UUID().uuidString)"
        let freshDefaults = UserDefaults(suiteName: freshSuite)!
        defer { freshDefaults.removePersistentDomain(forName: freshSuite) }
        let loaded = AlwaysAllowStore(url: box.url, defaults: freshDefaults).load()
        #expect(loaded.rules.isEmpty)
        #expect(loaded.problem != nil)
    }

    @Test("权限过宽、属主不是自己、不是普通文件、JSON 坏掉:整份不加载并说明原因;读不了的那份与指纹对不上同样改名留着")
    func fileChecks() throws {
        let box = sandbox()
        defer { clean(box) }
        let store = AlwaysAllowStore(url: box.url, defaults: box.defaults)
        try store.save(["cmd-q"])

        // 不敢读的不碰:文件留在原处,每次启动都提示,到用户处理为止
        chmod(box.url.path, 0o644)
        let wide = store.load()
        #expect(wide.rules.isEmpty)
        #expect(wide.problem?.contains("644") == true)
        #expect(FileManager.default.fileExists(atPath: box.url.path))
        chmod(box.url.path, 0o600)

        let otherUser = AlwaysAllowStore(url: box.url, userID: getuid() + 1, defaults: box.defaults).load()
        #expect(otherUser.rules.isEmpty)
        #expect(otherUser.problem?.contains("属主") == true)
        #expect(rejectedCopies(in: box.dir).isEmpty)

        // 读得了但不是清单格式:改名留着、提示里带新文件名;不在原处等下一次写盘悄悄盖掉,下次启动不再报
        try "不是 JSON".write(to: box.url, atomically: true, encoding: .utf8)
        chmod(box.url.path, 0o600)
        let broken = store.load()
        #expect(broken.rules.isEmpty)
        #expect(broken.problem?.contains("格式") == true)
        #expect(broken.problem?.contains("原文件改名成") == true)
        #expect(!FileManager.default.fileExists(atPath: box.url.path))
        #expect(rejectedCopies(in: box.dir).count == 1)
        #expect(store.load() == .init(rules: [], problem: nil))

        try FileManager.default.createDirectory(at: box.url, withIntermediateDirectories: true)
        let dir = store.load()
        #expect(dir.rules.isEmpty)
        #expect(dir.problem?.contains("不是普通文件") == true)
    }

    @Test("留底:文件名是「毫秒时间-随机后缀」,各不相同;只留最近几份")
    func rejectedCopiesKeepTheNewest() async throws {
        let box = sandbox()
        defer { clean(box) }
        try FileManager.default.createDirectory(at: box.dir, withIntermediateDirectories: true)
        let store = AlwaysAllowStore(url: box.url, defaults: box.defaults)
        let rounds = AlwaysAllowStore.keptRejectedCopies + 2
        var starts: [Int] = []
        for round in 0..<rounds {
            try "{不是清单 \(round)".write(to: box.url, atomically: true, encoding: .utf8)
            chmod(box.url.path, 0o600)
            starts.append(Int(Date().timeIntervalSince1970 * 1000))
            #expect(store.load().rules.isEmpty)
            try await Task.sleep(for: .milliseconds(3)) // 错开:每一份的时间戳都落在下一轮开始之前
        }

        let kept = rejectedCopies(in: box.dir).sorted()
        #expect(kept.count == AlwaysAllowStore.keptRejectedCopies)
        let pattern = #"^always-allow\.rejected-\d+-[0-9a-f]{8}\.json$"#
        #expect(kept.allSatisfy { $0.range(of: pattern, options: .regularExpression) != nil })
        #expect(Set(kept).count == kept.count)
        // 留的是最后挪的那几份:第 i 份的时间戳落在本轮开始与下一轮开始之间
        let stamps = kept.map { name in Int(name.split(separator: "-")[2]) ?? 0 }
        let latest = Array(starts.dropFirst(2))
        #expect(stamps.count == latest.count)
        for (offset, stamp) in stamps.enumerated() {
            #expect(stamp >= latest[offset])
            if offset + 1 < latest.count { #expect(stamp < latest[offset + 1]) }
        }
    }
}

/// 权限选项模型与组装:选档、撤销、落盘;干活 Agent 池按根事件认来源;主 Agent 请求尾部带权限档。
@MainActor
@Suite("PermissionOptions 与端到端", .timeLimit(.minutes(1)))
struct PermissionOptionsTests {
    @Test("选档、审批后清单同步、撤销与全部撤销都落盘")
    func optionsSyncAndPersist() async throws {
        let dir = TestTempRoot.url.appendingPathComponent("vela-opt-\(UUID().uuidString)")
        let suite = "vela.test.opt.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suite)
        }
        let store = AlwaysAllowStore(url: dir.appendingPathComponent("always-allow.json"), defaults: defaults)
        let state = PermissionState()
        let options = PermissionOptions(state: state, store: store)
        let signal = ChangeSignal()
        signal.watch(options.$mode)
        signal.watch(options.$rules)
        #expect(options.mode == .standard)
        #expect(options.rules.isEmpty)

        options.select(.autoApprove)
        try await signal.until { options.mode == .autoApprove }
        #expect(state.mode == .autoApprove)

        // 审批卡在后台 actor 里往 state 加一条:界面跟着刷新并落盘
        state.allowAlways("script")
        state.allowAlways("run-shortcut:倒计时")
        try await signal.until { options.rules.count == 2 }
        await options.flushWrites()
        #expect(options.rules.map(\.label.kind) == ["快捷指令", "命令"])
        #expect(store.load().rules == ["run-shortcut:倒计时", "script"])

        options.revoke("run-shortcut:倒计时")
        try await signal.until { options.rules.map(\.key) == ["script"] }
        await options.flushWrites()
        #expect(store.load().rules == ["script"])
        #expect(state.alwaysRules == ["script"])

        options.revokeAll()
        try await signal.until { options.rules.isEmpty }
        await options.flushWrites()
        #expect(store.load().rules.isEmpty)
    }

    @Test("「这场对话里」:跟着记下的走,撤一条、全撤;换对话后是新的那份")
    func conversationEntries() async throws {
        let state = PermissionState()
        let kind = GateClass(key: "script", scope: "普通命令")
        state.conversations.current.remember([kind], allowed: true)
        let options = PermissionOptions(state: state)
        #expect(options.conversationEntries.map(\.key) == ["script"]) // 建的时候就读到
        let signal = ChangeSignal()
        signal.watch(options.$conversationEntries)

        state.conversations.current.remember([GateClass(key: "foreground", scope: "用前台,不分应用")], allowed: false)
        try await signal.until { options.conversationEntries.count == 2 }
        #expect(options.conversationEntries.map(\.title) == ["普通命令", "不让用前台"])

        options.forgetInConversation("script")
        try await signal.until { options.conversationEntries.map(\.key) == ["foreground"] }
        #expect(state.conversations.current.decision(for: "script") == nil)
        options.forgetConversation()
        try await signal.until { options.conversationEntries.isEmpty }

        state.conversations.current.remember([kind], allowed: true)
        try await signal.until { options.conversationEntries.count == 1 }
        state.conversations.startConversation()
        try await signal.until { options.conversationEntries.isEmpty }
        state.conversations.current.remember([kind], allowed: true)
        try await signal.until { options.conversationEntries.count == 1 }
    }

    @Test("设置页里撤掉一类:下一次同样的调用立刻再问")
    func revokedAsksAgain() async throws {
        let state = PermissionState()
        let options = PermissionOptions(state: state)
        let approver = AlwaysAnswer()
        let gate = GatedExecutor(inner: Ran(), chain: .standard(), approver: approver,
                                 conversation: state.conversations.current, permissions: state)
        let call = ToolCall(name: "quit_app", args: ["name": "备忘录"])
        _ = try await gate.execute(call)
        _ = try await gate.execute(call)
        #expect(approver.count == 1)
        options.revoke("quit")
        _ = try await gate.execute(call)
        #expect(approver.count == 2)
    }

    private struct Ran: ToolExecuting {
        let specs: [ToolSpec] = []
        func execute(_: ToolCall) async -> ToolResult { .success("ok") }
    }

    private final class AlwaysAnswer: Approving, @unchecked Sendable {
        private let lock = NSLock()
        private var asked = 0
        var count: Int { lock.withLock { asked } }
        func approve(_: ApprovalRequest) async -> Approval {
            lock.withLock { asked += 1 }
            return .always
        }
    }

    @Test("定义指纹跟清单存在同一个文件里")
    func definitionsRoundTrip() throws {
        let dir = TestTempRoot.url.appendingPathComponent("vela-defs-\(UUID().uuidString)")
        let suite = "vela.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            try? FileManager.default.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suite)
        }
        let store = AlwaysAllowStore(url: dir.appendingPathComponent("always-allow.json"), defaults: defaults)
        try store.save(["mcp-tool:a/x"], definitions: ["mcp-tool:a/": "abc"])
        #expect(store.load() == .init(rules: ["mcp-tool:a/x"], definitions: ["mcp-tool:a/": "abc"]))
    }

    @Test("清单存不了盘:告诉用户(这次运行内照常生效)")
    func persistFailureIsReported() async throws {
        let dir = TestTempRoot.url.appendingPathComponent("vela-opt-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        // 清单的位置上是一个目录:写不进去
        let url = dir.appendingPathComponent("always-allow.json")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let suite = "vela.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = PermissionState()
        let options = PermissionOptions(state: state, store: AlwaysAllowStore(url: url, defaults: defaults))
        let signal = ChangeSignal()
        signal.watch(options.$rules)
        var problems: [String] = []
        options.onProblem = { problems.append($0) }
        state.allowAlways("cmd-q")
        try await signal.until { options.rules.count == 1 } // 变化送到界面时,落盘也已排上
        await options.flushWrites()
        #expect(problems.count == 1)
        #expect(problems.first?.contains("没能存盘") == true)
        #expect(state.alwaysRules == ["cmd-q"]) // 内存里照常生效
    }

    @Test("主 Agent 请求尾部:标准档什么都不多带;自动放行与只读规划带权限档说明")
    func mainContextShowsMode() async {
        struct Base: RuntimeContextProviding {
            let text: String
            func render() async -> String { text }
        }
        let state = PermissionState()
        let emptyBase = PermissionAwareContext(base: Base(text: ""), permissions: state)
        let withTasks = PermissionAwareContext(base: Base(text: "<vela:tasks>\nt1 desktop\n</vela:tasks>"), permissions: state)

        #expect(await emptyBase.render() == "")
        #expect(await withTasks.render() == "<vela:tasks>\nt1 desktop\n</vela:tasks>")

        state.setMode(.readOnly)
        #expect(await emptyBase.render().contains("只读规划"))
        let combined = await withTasks.render()
        #expect(combined.hasPrefix("<vela:tasks>"))
        #expect(combined.contains("<vela:permission>"))
        #expect(combined.contains("只读规划"))

        state.setMode(.autoApprove)
        #expect(await emptyBase.render().contains("自动放行"))
    }

    /// 一件任务在池里怎么过:档位与清单
    enum Setting: CaseIterable {
        case autoApprove, standard, listed, readOnly

        @MainActor func permissions() -> PermissionState {
            switch self {
            case .autoApprove: PermissionState(mode: .autoApprove)
            case .standard: PermissionState()
            case .listed: PermissionState(alwaysRules: ["script-push"])
            case .readOnly: PermissionState(mode: .readOnly)
            }
        }
    }

    @Test("Webhook 起头的任务与别的任务一样按权限档与「始终允许」(2026-12-24 用户定)", arguments: Setting.allCases)
    func webhookTaskFollowsPermissions(setting: Setting) async throws {
        let store = EventStore.inMemory()
        let hub = EventHub(store: store, routes: BuiltinRoutes.table)
        let board = TaskLedger(appSource: BuiltinRoutes.appSource)
        let signal = ChangeSignal()
        signal.watch(board)
        await TaskBoardStartup.run(hub: hub, board: board, onProblem: { _ in })

        let script = AssistantMessage(text: "", calls: [ToolCall(id: "s", name: "run_script", args: ["command": "git push"])])
        let model = WorkerAgentPoolTests.Model([script, WorkerAgentPoolTests.say("好了")])
        model.notify(signal)
        let approvals = TaskCardApprover()
        signal.watch(approvals.$pending)
        let permissions = setting.permissions()

        let runners = AgentProfile.builtinWorkers.map { profile in
            WorkerAgentRunner(profile: profile, occupancy: ScreenOccupancy(), model: model, tools: WorkerAgentPoolTests.Tools(),
                              sensors: WorkerAgentPoolTests.Screen(), approvals: approvals, permissions: permissions,
                              frontmostBundleID: { nil }, landing: { $0 })
        }
        let pool = WorkerAgentPool(runners: runners, startupBoundary: 0, eventsUnderRoot: { root in
            (try? store.events(rootSeq: root).events) ?? []
        }, screen: ScreenOccupancy())
        let node = SignallingNode(WorkerAgentNode(id: "desktop", pool: pool), signal: signal)
        await hub.connect(node)

        // 假主 Agent:收到 Webhook 事件就原样派一件 task.desktop(经产出句柄保留 rootSeq)
        struct ForwardingMain: EventNode {
            let id = TaskRouteRules.mainNodeID
            func handle(_ event: SubscriberEvent, emit: EmitHandle) async throws {
                guard event.type.hasPrefix("webhook.") else { return }
                await emit.emit(SourceEvent(id: "d-t-hook", type: "task.desktop", subject: "t-hook",
                                            body: .object(["instruction": .string("查状态")])))
            }
        }
        await hub.connect(ForwardingMain())
        await hub.receive(SourceEvent(id: "w1", type: "webhook.ci", summary: "ci",
                                      body: .object(["name": .string("ci"), "instruction": .string("查状态")])),
                          from: TriggerConfig.webhookEntry)

        try await signal.until { [.completed, .awaitingApproval].contains(board.card(taskID: "t-hook")?.column) }
        #expect(approvals.pending.map(\.taskID) == (setting == .standard ? ["t-hook"] : []))
        if setting == .standard {
            #expect(approvals.pending.first?.alwaysScope != nil)
            answerApproval(approvals, taskID: "t-hook", approved: true)
        }
        try await signal.until { board.card(taskID: "t-hook")?.column == .completed }
        let fed = model.requests.last?.items.compactMap { item -> String? in
            if case .toolResult(_, _, let result) = item { return result.detail } else { return nil }
        }
        #expect((fed?.last?.contains("只读规划档") == true) == (setting == .readOnly))
        // 其余三档:命令真的跑了,喂回模型的是工具自己的结果
        #expect((fed?.last?.contains("run_script 完成") == true) == (setting != .readOnly))
    }
}

/// 按任务号找到挂着的请求、按编号答(ADR-0036 第 3.5 节;这件任务没挂着就什么都不做)
@MainActor
private func answerApproval(_ approvals: TaskCardApprover, taskID: String, approved: Bool) {
    guard let card = approvals.pending.first(where: { $0.taskID == taskID }) else { return }
    approvals.answer(requestID: card.requestID, decision: approved ? .allowed : .denied, from: .mac)
}

/// 权限档的存取(ADR-0025,2026-12-23 改定):每次换档都记住,重启后接着用
@Suite("PermissionModeStore")
struct PermissionModeStoreTests {
    private let defaults = UserDefaults(suiteName: TestTempRoot.url.appendingPathComponent("vela-mode-\(UUID().uuidString)").path)!

    /// 模拟一次启动:读上次的档,接上存盘
    private func launch() -> PermissionState {
        let store = PermissionModeStore(defaults: defaults)
        let state = PermissionState(mode: store.load())
        store.follow(state)
        return state
    }

    @Test("第一次启动是「标准」;换到哪一档,下次启动就是哪一档", arguments: PermissionMode.allCases)
    func remembers(mode: PermissionMode) {
        let first = launch()
        #expect(first.mode == .standard)
        first.setMode(.readOnly)
        first.setMode(mode)
        #expect(launch().mode == mode)
    }

    @Test("存的认不出:按「标准」")
    func unknownValue() {
        defaults.set("everything", forKey: PermissionModeStore.key)
        #expect(launch().mode == .standard)
    }

    @Test("清单变了不动存着的档")
    func rulesDoNotTouchMode() {
        launch().allowAlways("cmd-q")
        #expect(defaults.object(forKey: PermissionModeStore.key) == nil)
    }
}
