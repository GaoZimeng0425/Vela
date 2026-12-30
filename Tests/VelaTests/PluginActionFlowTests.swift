import EventCore
import Foundation
import Session
import StatusSurface
import Testing
import TestTempRoot
@testable import AgentCore
@testable import TaskBoard
@testable import Vela

/// 整条路:agent 调插件的动作 → 真进程(/bin/sh + curl)领走、回话 → 结果回到叫它的那一方
@MainActor
@Suite("插件动作整条路", .serialized, .timeLimit(.minutes(5)))
struct PluginActionFlowTests {
    typealias Model = WorkerAgentPoolTests.Model

    private static let script = """
    i=0
    while [ $i -lt 20 ]; do
      i=$((i+1))
      job=$(curl -s -m 30 -H "Authorization: Bearer $VELA_EVENT_TOKEN" "$VELA_EVENT_URL") || break
      n=$(printf %s "$job" | sed -n 's/.*"action":"\\([a-z0-9]*\\)".*/\\1/p')
      [ -n "$n" ] || continue
      echo "领走 $n"
      ok=true
      # 问出去的那句要晚一点回:回得太快会在问它的这一轮里就读到,测不到「叫醒」
      # hold:等测试放行才回,最多等 60 秒
      case "$job" in
        *fast*) ;;
        *hold*) k=0; while [ ! -e "${0%/*}/release" ] && [ $k -lt 200 ]; do k=$((k+1)); sleep 0.1; done ;;
        *slow*|*list_files*) sleep 1 ;;
      esac
      case "$job" in *bad*) ok=false ;; esac
      body="{\\"action\\":\\"$n\\",\\"ok\\":$ok,\\"content\\":\\"回话-$n\\"}"
      curl -s -m 5 -H "Authorization: Bearer $VELA_EVENT_TOKEN" -d "$body" "$VELA_EVENT_URL" >/dev/null
    done
    cat >/dev/null
    """

    private final class Panel: StatusPresenting {
        var gateChoices: GateChoices?
        func show(_ phase: SessionPhase) {}
        func showHeard(_ text: String?) {}
    }

    private struct Rig {
        let base: URL
        let store: EventStore
        let main: MainAgentRunner
        let agents: AgentAssembly
        let plugins: PluginMounting
        let feed: ChatFeed
        let permissions: PermissionState
    }

    private static let actions = #"""
    ,"actions":[{"name":"rename_file","description":"改名","inputSchema":{"type":"object","properties":{"name":{"type":"string"}}}},
    {"name":"list_files","description":"列文件","answers":true,"inputSchema":{"type":"object","properties":{"name":{"type":"string"}}}},
    {"name":"wipe","description":"清空","permission":"ask","inputSchema":{"type":"object","properties":{}}}]
    """#

    private func install(_ base: URL) throws {
        let code = base.appendingPathComponent("code")
        let folder = base.appendingPathComponent("plugins/box")
        try FileManager.default.createDirectory(at: code.appendingPathComponent(".claude-plugin"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let manifest = #"{"name":"box","services":{"s":{"command":"/bin/sh","args":["${CLAUDE_PLUGIN_ROOT}/run.sh"]"#
            + Self.actions.replacingOccurrences(of: "\n", with: "") + "}}}"
        try Data(manifest.utf8).write(to: code.appendingPathComponent(".claude-plugin/plugin.json"))
        try Data(Self.script.utf8).write(to: code.appendingPathComponent("run.sh"))
        let state = #"{"version":1,"source":{"kind":"folder","path":"\#(code.path)"},"enabled":true,"values":{}}"#
        try Data(state.utf8).write(to: folder.appendingPathComponent("state.json"))
    }

    private func makeRig(main mainModel: Model, worker workerModel: Model, workerPlugins: [String] = [],
                         mainPlugins: [String] = ["box"],
                         store: EventStore = .inMemory(), routes: RouteTable = BuiltinRoutes.table) async throws -> Rig {
        let base = TestTempRoot.url.appendingPathComponent("plugin-flow-\(UUID().uuidString)")
        try install(base)
        let hub = EventHub(store: store, routes: routes)
        let permissions = PermissionState(mode: .autoApprove)
        let plugins = PluginMounting(.init(
            root: base.appendingPathComponent("plugins"), home: base,
            environment: { ["HOME": base.path, "PATH": "/usr/bin:/bin"] },
            deliver: { await hub.submit($0, from: PluginRoutes.nodeID) },
            watch: { _ in }, unwatch: { _ in }, secrets: ConfigSecrets(store: MemoryKeychain()),
            agents: PluginFixture.agents(in: base), log: { _ in }, notice: { _ in }, permissions: permissions))
        let board = TaskLedger(appSource: BuiltinRoutes.appSource)
        let startup = Task { await TaskBoardStartup.run(hub: hub, board: board, onProblem: { _ in }) }
        let feed = ChatFeed()
        let approvals = TaskCardApprover()
        let sessions = try AgentSessions(root: base.appendingPathComponent("sessions")) { _ in }
        let workers = AgentProfile.builtinWorkers.map { builtin in
            let profile = AgentProfile(id: builtin.id, summary: builtin.summary, systemPrompt: "干活",
                                       usesScreen: false, plugins: workerPlugins)
            return WorkerAgentRunner(profile: profile, occupancy: ScreenOccupancy(), model: workerModel,
                                     tools: WorkerAgentPoolTests.Tools(), sensors: WorkerAgentPoolTests.Screen(),
                                     approvals: approvals, permissions: permissions,
                                     frontmostBundleID: { nil }, landing: { $0 }, sessions: sessions)
        }
        let tools = AgentAssembly.mainTools(routes: BuiltinRoutes.table, board: board)
        let profile = AgentProfile(id: "main", summary: "主", systemPrompt: "测试", plugins: mainPlugins)
        let catalog = plugins.tools(for: profile, local: tools, caller: .main, handle: { tools.currentHandle })
        let main = MainAgentRunner(profile: profile, model: mainModel, tools: catalog, status: Panel(),
                                   sessions: sessions, feed: feed, approvals: approvals, permissions: permissions)
        let agents = AgentAssembly(.init(hub: hub, board: board, feed: feed, main: main, tools: tools, workers: workers,
                                         approvals: approvals, sessions: sessions, plugins: plugins,
                                         releasePointing: { _ in }))
        await agents.start(after: startup)
        await plugins.start()
        #expect(await wait { await plugins.state(of: "box") == .connected(services: 1) })
        return Rig(base: base, store: store, main: main, agents: agents, plugins: plugins, feed: feed,
                   permissions: permissions)
    }

    /// 最多等 60 秒
    private func wait(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<3000 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    private func finish(_ rig: Rig) {
        rig.plugins.stopForExit()
        try? FileManager.default.removeItem(at: rig.base)
    }

    private func texts(_ model: Model) -> [String] {
        model.requests.flatMap(\.items).map { "\($0)" }
    }

    private func call(_ name: String, _ args: [String: String] = [:]) -> AssistantMessage {
        MainAgentNodeTests.call(name, args)
    }

    @Test("主 Agent:改名交出去当场返回;做成了不为它开一轮,下一次说话带上一行;作者要每次都问的动作也在目录里")
    func mainAction() async throws {
        let model = Model([call(EventTools.send, eventArgs("box.rename_file", ["name": "a"])), WorkerAgentPoolTests.say("交给插件了"),
                           WorkerAgentPoolTests.say("嗯")])
        let rig = try await makeRig(main: model, worker: Model([WorkerAgentPoolTests.say("x")]))
        defer { finish(rig) }
        rig.agents.entries.typed("改个名")
        #expect(await wait { (try? rig.store.events(ofType: "outcome.*").events.count) == 1 })
        #expect(await wait { !rig.main.isRunning && model.requests.count >= 2 })
        let names = model.requests[0].tools.map(\.name)
        #expect(names.contains(EventTools.send) && names.contains(EventTools.list))
        #expect(!names.contains { $0.hasPrefix("plugin__") })
        let roster = try #require(model.requests[0].items.compactMap { item -> String? in
            guard case .user(let text) = item, text.hasPrefix(ChatProjection.pluginRosterPrefix) else { return nil }
            return text
        }.first)
        #expect(roster.contains("- box.rename_file:") && roster.contains("- box.wipe:"))
        #expect(texts(model).contains { $0.contains("交给插件「box」了") })
        #expect(model.requests.count == 2)
        rig.agents.entries.typed("好了吗")
        #expect(await wait { model.requests.count == 3 })
        #expect(model.requests[2].items.contains { "\($0)".contains("box 的 rename_file 做成了") })
        #expect(rig.feed.messages.contains { "\($0)".contains("box 的 rename_file 做成了") })
    }

    @Test("装配好的主 Agent 与干活 Agent 都看到插件清单;关掉之后下一句带上新的;对话窗口里没有")
    func rosterReachesAgents() async throws {
        let mainModel = Model([call("dispatch_task", ["kind": "desktop", "instruction": "看看"]),
                               WorkerAgentPoolTests.say("派了"), WorkerAgentPoolTests.say("知道了"), WorkerAgentPoolTests.say("嗯")])
        let worker = Model([WorkerAgentPoolTests.say("好了")])
        let rig = try await makeRig(main: mainModel, worker: worker, workerPlugins: ["box"])
        defer { finish(rig) }
        rig.agents.entries.typed("干活")
        #expect(await wait { mainModel.requests.count == 3 && !rig.main.isRunning })
        #expect(rosterLines(mainModel.requests[0]) == ["- box:开着。"])
        #expect(worker.requests.first.map(rosterLines) == ["- box:开着。"])
        _ = await rig.plugins.setEnabled(false, plugin: "box")
        rig.agents.entries.typed("好了吗")
        #expect(await wait { mainModel.requests.count == 4 })
        // 开关插件不动工具清单(动了整段对话的缓存作废)
        #expect(mainModel.requests[3].tools == mainModel.requests[0].tools)
        #expect(mainModel.requests[0].tools.contains { $0.name == EventTools.send })
        #expect(rosterLines(mainModel.requests[3]).last == "- box:没开。用户在设置的「插件」里打开才能用。")
        #expect(!rig.feed.messages.contains { "\($0)".contains("插件清单") })
    }

    @Test("一轮进行到一半:关掉的当场发不出,打开后同一轮的下一步就发得出去;工具清单不动")
    func switchedMidTurn() async throws {
        let send = call(EventTools.send, eventArgs("box.rename_file", ["name": "a"]))
        // 模型第 1、2 次请求先扣住:它那句话放出来之前开关插件
        let model = Model([send, send, WorkerAgentPoolTests.say("好了")], holding: [1, 2])
        let rig = try await makeRig(main: model, worker: Model([WorkerAgentPoolTests.say("x")]))
        defer { finish(rig) }
        let state = rig.base.appendingPathComponent("plugins/box/state.json")
        let on = try Data(contentsOf: state)
        rig.agents.entries.typed("改个名")
        #expect(await wait { model.requests.count == 1 })
        _ = await rig.plugins.setEnabled(false, plugin: "box")
        model.release(1)
        #expect(await wait { model.requests.count == 2 })
        #expect(model.requests[1].items.contains { "\($0)".contains("没有交出去") })
        try on.write(to: state)
        _ = await rig.plugins.reload()
        // 服务接入之前交出去的会回「还没接入」:那是另一回事
        #expect(await wait { await rig.plugins.state(of: "box") == .connected(services: 1) })
        model.release(2)
        // 打开后插件自己也回了话(改名做成或没做成),主 Agent 可能因此多一次请求
        #expect(await wait { model.requests.count >= 3 })
        #expect(model.requests[2].items.contains { "\($0)".contains("交给插件「box」了") },
                "\(String(describing: model.requests[2].items.last))")
        #expect(model.requests.allSatisfy { $0.tools == model.requests[0].tools })
    }

    @Test("主 Agent 没挂的插件,清单里写着哪个干活 Agent 能用")
    func rosterNamesHolders() async throws {
        let model = Model([WorkerAgentPoolTests.say("嗯")])
        let rig = try await makeRig(main: model, worker: Model([WorkerAgentPoolTests.say("x")]), workerPlugins: ["box"],
                                    mainPlugins: [])
        defer { finish(rig) }
        rig.agents.entries.typed("在吗")
        #expect(await wait { model.requests.count == 1 })
        let line = try #require(model.requests.first.map(rosterLines)?.first)
        #expect(line.hasPrefix("- box:开着,没给你用,") && line.contains("desktop"), "\(line)")
    }

    private func rosterLines(_ request: ModelRequest) -> [String] {
        request.items.flatMap { item -> [String] in
            guard case .user(let text) = item, text.hasPrefix(ChatProjection.pluginRosterPrefix) else { return [] }
            return text.split(separator: "\n").filter { $0.hasPrefix("- ") }.map(String.init)
        }
    }

    @Test("主 Agent:问出去的,内容到了叫醒它")
    func mainAnswer() async throws {
        let model = Model([call(EventTools.send, eventArgs("box.list_files")), WorkerAgentPoolTests.say("在查"),
                           WorkerAgentPoolTests.say("查到了")])
        let rig = try await makeRig(main: model, worker: Model([WorkerAgentPoolTests.say("x")]))
        defer { finish(rig) }
        rig.agents.entries.typed("有哪些文件")
        #expect(await wait { model.requests.count == 3 })
        let woken = model.requests[2].items.map { "\($0)" }
        #expect(woken.contains { $0.contains("box 的 list_files 有结果了") && $0.contains("回话-") })
    }

    @Test("主 Agent:没做成的叫醒它")
    func mainFailure() async throws {
        let model = Model([call(EventTools.send, eventArgs("box.rename_file", ["name": "bad"])), WorkerAgentPoolTests.say("交给插件了"),
                           WorkerAgentPoolTests.say("没改成")])
        let rig = try await makeRig(main: model, worker: Model([WorkerAgentPoolTests.say("x")]))
        defer { finish(rig) }
        rig.agents.entries.typed("改个名")
        #expect(await wait { model.requests.count == 3 })
        #expect(texts(model).contains { $0.contains("box 的 rename_file 没做成") && $0.contains("回话-") })
    }

    @Test("干活 Agent 收工之后才回来的失败:往上交给主 Agent")
    func failureAfterWorkerFinished() async throws {
        let mainModel = Model([call("dispatch_task", ["kind": "desktop", "instruction": "改名"]),
                               WorkerAgentPoolTests.say("派了"), WorkerAgentPoolTests.say("知道了")])
        let worker = Model([call(EventTools.send, eventArgs("box.rename_file", ["name": "bad-slow"])), WorkerAgentPoolTests.say("交出去了")])
        let rig = try await makeRig(main: mainModel, worker: worker, workerPlugins: ["box"])
        defer { finish(rig) }
        rig.agents.entries.typed("改个名")
        #expect(await wait { texts(mainModel).contains { $0.contains("box 的 rename_file 没做成") } })
        #expect(try rig.store.events(ofType: "outcome.*").events.count == 2)
    }

    /// 等到服务真领走:它领到就打一行日志
    private func claimed(_ rig: Rig) async throws {
        #expect(await wait { await rig.plugins.log(of: "box").contains { $0.contains("领走") } })
    }

    private func sure(_ rig: Rig) -> String? {
        (try? rig.store.events(ofType: "outcome.*").events.first).flatMap { MainAgentPort.fields($0.body)["sure"] }
    }

    private func slowRename(_ name: String = "slow") -> Model {
        Model([call(EventTools.send, eventArgs("box.rename_file", ["name": name])), WorkerAgentPoolTests.say("交给插件了"),
               WorkerAgentPoolTests.say("知道了")])
    }

    @Test("做到一半进程被杀:说不确定做没做")
    func processKilled() async throws {
        let rig = try await makeRig(main: slowRename("hold"), worker: Model([WorkerAgentPoolTests.say("x")]))
        defer { finish(rig) }
        rig.agents.entries.typed("改个名")
        try await claimed(rig)
        for entry in PluginLeftovers(file: rig.base.appendingPathComponent("plugins/.running.json")).read() {
            kill(entry.pid, SIGKILL)
        }
        #expect(await wait { sure(rig) == "false" })
    }

    @Test("关插件、改定义重起:先等手上那件回话", arguments: [false, true])
    func drainsFirst(changed: Bool) async throws {
        let rig = try await makeRig(main: slowRename("hold"), worker: Model([WorkerAgentPoolTests.say("x")]))
        defer { finish(rig) }
        rig.agents.entries.typed("改个名")
        try await claimed(rig)
        // 定义变了的,撤同意要赶在排空之前:撤掉那一刻手上那件还没回话
        rig.permissions.allowAlways("plugin-action:box/added")
        let (store, answered) = (rig.store, PluginCollected<Int>())
        rig.permissions.onChange { _ in answered.add((try? store.events(ofType: "outcome.*").events.count) ?? -1) }
        if changed {
            let file = rig.base.appendingPathComponent("code/.claude-plugin/plugin.json")
            let manifest = try String(contentsOf: file, encoding: .utf8)
            try Data(manifest.replacingOccurrences(of: #""command":"/bin/sh","#, with: #""command":"/bin/sh","env":{"A":"1"},"#).utf8)
                .write(to: file)
        } else {
            let file = rig.base.appendingPathComponent("plugins/box/state.json")
            let state = try String(contentsOf: file, encoding: .utf8)
            try Data(state.replacingOccurrences(of: #""enabled":true"#, with: #""enabled":false"#).utf8).write(to: file)
        }
        async let reloaded = rig.plugins.reload()
        // 改定义:撤完同意才放行;关插件没有可等的信号,稍等一下让它进到排空
        if changed {
            #expect(await wait { !answered.all.isEmpty })
        } else {
            try await Task.sleep(for: .milliseconds(300))
        }
        try Data().write(to: rig.base.appendingPathComponent("code/release"))
        _ = await reloaded
        #expect(try rig.store.events(ofType: "outcome.*").events.map(\.type) == ["outcome.completed.box.rename_file"])
        #expect(answered.all == (changed ? [0] : []), "\(answered.all)")
    }

    @Test("改定义重起时撤下的那件:说的是重新启动了")
    func restartWithdraws() async throws {
        let model = Model([call(EventTools.send, eventArgs("box.rename_file", ["name": "slow"])),
                           call(EventTools.send, eventArgs("box.rename_file", ["name": "slow2"])),
                           WorkerAgentPoolTests.say("交给插件了"), WorkerAgentPoolTests.say("知道了")])
        let rig = try await makeRig(main: model, worker: Model([WorkerAgentPoolTests.say("x")]))
        defer { finish(rig) }
        rig.agents.entries.typed("改两个名")
        #expect(await wait { (try? rig.store.events(ofType: "action.*").events.count) == 2 })
        let file = rig.base.appendingPathComponent("code/.claude-plugin/plugin.json")
        let manifest = try String(contentsOf: file, encoding: .utf8)
        try Data(manifest.replacingOccurrences(of: #""command":"/bin/sh","#, with: #""command":"/bin/sh","env":{"A":"1"},"#).utf8)
            .write(to: file)
        _ = await rig.plugins.reload()
        let failed = try rig.store.events(ofType: "outcome.failed.*").events
        #expect(failed.map { MainAgentPort.fields($0.body)["message"]?.contains("重新启动了") } == [true])
    }

    @Test("上次没交到主 Agent 手上的插件结果:重启后当既成的事实收,不标未处理")
    func pendingOutcomeAfterRestart() async throws {
        let url = TestTempRoot.url.appendingPathComponent("plugin-pending-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let hub = EventHub(store: try EventStore(url: url), routes: BuiltinRoutes.table)
            let action = await hub.submit(SourceEvent(id: "action:k1", type: "action.box.rename_file", subject: "k1", summary: "box",
                                                      body: .object(["by": .string("main")])), from: "main").recorded
            let parent = try #require(action)
            _ = await hub.submit(PluginOutcome.failed(parent, number: "k1", failure: .notDone("上次没做成")),
                                 from: PluginRoutes.nodeID, after: parent)
        }
        let model = Model([WorkerAgentPoolTests.say("知道了")])
        let rig = try await makeRig(main: model, worker: Model([WorkerAgentPoolTests.say("x")]), store: try EventStore(url: url))
        defer { finish(rig) }
        #expect(await wait { texts(model).contains { $0.contains("上次没做成") } })
    }

    @Test("重启前没结果的:启动时补一条,主 Agent 当既成的事收下")
    func restartRecovery() async throws {
        let url = TestTempRoot.url.appendingPathComponent("plugin-restart-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let hub = EventHub(store: try EventStore(url: url), routes: BuiltinRoutes.table)
            _ = await hub.submit(SourceEvent(id: "action:k1", type: "action.box.rename_file", subject: "k1", summary: "box",
                                             body: .object(["by": .string("main")])), from: "main")
        }
        let model = Model([WorkerAgentPoolTests.say("知道了")])
        let rig = try await makeRig(main: model, worker: Model([WorkerAgentPoolTests.say("x")]), store: try EventStore(url: url))
        defer { finish(rig) }
        #expect(await wait { texts(model).contains { $0.contains("Vela 重启了") } })
    }

    @Test("服务马上回话:内容恰好读到一次")
    func fastReplyReadOnce() async throws {
        let model = Model([call(EventTools.send, eventArgs("box.list_files", ["name": "fast"])), WorkerAgentPoolTests.say("在查"),
                           WorkerAgentPoolTests.say("查到了"), WorkerAgentPoolTests.say("嗯"), WorkerAgentPoolTests.say("嗯")])
        let rig = try await makeRig(main: model, worker: Model([WorkerAgentPoolTests.say("x")]))
        defer { finish(rig) }
        rig.agents.entries.typed("有哪些文件")
        #expect(await wait { texts(model).contains { $0.contains("回话-") } })
        #expect(await wait { !rig.main.isRunning })
        let before = model.requests.count
        rig.agents.entries.typed("还有吗")
        #expect(await wait { model.requests.count > before && !rig.main.isRunning })
        let last = try #require(model.requests.last)
        #expect(last.items.filter { "\($0)".contains("回话-") }.count == 1)
    }

    @Test("干活 Agent:做成了那一行在下一个步边界带给它,不带给主 Agent")
    func workerStepNote() async throws {
        let mainModel = Model([call("dispatch_task", ["kind": "desktop", "instruction": "改名再数"]),
                               WorkerAgentPoolTests.say("派了"), WorkerAgentPoolTests.say("好")])
        let worker = Model([call(EventTools.send, eventArgs("box.rename_file", ["name": "a"])), call(EventTools.send, eventArgs("box.list_files")),
                            WorkerAgentPoolTests.say("在查"), WorkerAgentPoolTests.say("数完了")])
        let rig = try await makeRig(main: mainModel, worker: worker, workerPlugins: ["box"])
        defer { finish(rig) }
        rig.agents.entries.typed("改名再数")
        #expect(await wait { (try? rig.store.events(ofType: "task.completed").events.count) == 1 })
        #expect(texts(worker).contains { $0.contains("box 的 rename_file 做成了") })
        #expect(!texts(mainModel).contains { $0.contains("box 的 rename_file") || $0.contains("box 的 list_files") })
    }

    @Test("干活 Agent 问出去、失败记不下:不再干等,接着做完")
    func workerUnrecordedFailure() async throws {
        let table = BuiltinRoutes.table
        var nodes = table.nodes
        let plugin = try #require(nodes[PluginRoutes.nodeID])
        nodes[PluginRoutes.nodeID] = NodeDeclaration(consumes: plugin.consumes,
                                                     produces: plugin.produces.filter { $0 != "outcome.failed.*" })
        let mainModel = Model([call("dispatch_task", ["kind": "desktop", "instruction": "数"]), WorkerAgentPoolTests.say("派了"),
                               WorkerAgentPoolTests.say("好")])
        let worker = Model([call(EventTools.send, eventArgs("box.list_files", ["name": "hold"])), WorkerAgentPoolTests.say("在查"),
                            WorkerAgentPoolTests.say("没数成")])
        let rig = try await makeRig(main: mainModel, worker: worker, workerPlugins: ["box"],
                                    routes: RouteTable(nodes: nodes, routes: table.routes))
        defer { finish(rig) }
        rig.agents.entries.typed("数一下")
        try await claimed(rig)
        // 服务领走时干活 Agent 可能还没进入等待:这时就杀,失败会在它这一轮里读掉,走不到要测的那条路
        #expect(await wait { rig.agents.pool?.suspended.isEmpty == false })
        for entry in PluginLeftovers(file: rig.base.appendingPathComponent("plugins/.running.json")).read() {
            kill(entry.pid, SIGKILL)
        }
        #expect(await wait { (try? rig.store.events(ofType: "task.completed").events.count) == 1 })
        #expect(worker.requests.count == 3)
    }

    @Test("干活 Agent:问出去说完了先不交结果,内容到了接着做完")
    func workerWaitsForAnswer() async throws {
        let mainModel = Model([call("dispatch_task", ["kind": "desktop", "instruction": "数文件"]),
                               WorkerAgentPoolTests.say("派了")])
        let worker = Model([call(EventTools.send, eventArgs("box.list_files")), WorkerAgentPoolTests.say("在查"),
                            WorkerAgentPoolTests.say("数完了")])
        let rig = try await makeRig(main: mainModel, worker: worker, workerPlugins: ["box"])
        defer { finish(rig) }
        rig.agents.entries.typed("数一下")
        #expect(await wait { (try? rig.store.events(ofType: "task.completed").events.count) == 1 })
        try #require(worker.requests.count == 3)
        #expect(worker.requests[2].items.contains { "\($0)".contains("有结果了") })
        let done = try #require(try rig.store.events(ofType: "task.completed").events.first)
        #expect(MainAgentPort.fields(done.body)["conclusion"] == "数完了")
    }
}
