import EventCore
import Foundation
import Session
import TaskBoard
import Testing
import TestTempRoot
@testable import Vela

/// 用户定义的干活 Agent ~/.vela/agents/<id>.json(ADR-0016 第 1 条):解析、校验、同名覆盖内建、路由表认它。
@Suite("AgentProfileStore", .timeLimit(.minutes(5)))
struct AgentProfileStoreTests {
    private func tempDirectory() throws -> URL {
        let dir = TestTempRoot.url.appendingPathComponent("vela-agents-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func write(_ text: String, named name: String, in dir: URL) throws {
        try Data(text.utf8).write(to: dir.appendingPathComponent(name))
    }

    @Test("完整写法:每个字段都读到;tools 可以是数组(带尾部 *)或 \"all\"")
    func parsesFullFile() throws {
        let draft = try AgentProfileFile.parse(Data(#"""
        {"summary": "管 Git 仓库", "systemPrompt": "你是……", "tools": ["run_script", "mcp__github__*"],
         "skills": ["commit-style", "pr"], "mcp": ["github", "fs-1"],
         "plugins": ["folder-watch"], "observesScreen": false, "usesScreen": false, "maxConcurrent": 3}
        """#.utf8)).get()
        #expect(draft == AgentProfileFile.Draft(
            summary: "管 Git 仓库", systemPrompt: "你是……", tools: .only(["run_script", "mcp__github__*"]),
            skills: ["commit-style", "pr"], mcp: ["github", "fs-1"], plugins: ["folder-watch"],
            observesScreen: false, usesScreen: false, maxConcurrent: 3))
        #expect(try AgentProfileFile.parse(#"{"tools": "all"}"#.data(using: .utf8)!).get().tools == .all)
        #expect(try AgentProfileFile.parse(#"{"tools": []}"#.data(using: .utf8)!).get().tools == .only([]))
    }

    @Test("目录里有个管道文件:报出来、不读它,不会一直等着卡住启动")
    func pipeDoesNotHang() throws {
        let dir = try tempDirectory()
        #expect(mkfifo(dir.appendingPathComponent("stuck.json").path, 0o600) == 0)
        #expect(AgentProfileStore.load(from: dir).problems.count == 1)
    }

    @Test("只写 plugins 就行;名字写法不对的拒掉")
    func pluginsOnly() throws {
        let draft = try AgentProfileFile.parse(Data(#"{"plugins": ["folder-watch"]}"#.utf8)).get()
        #expect(!draft.isBlank && draft.plugins == ["folder-watch"])
        #expect(!AgentProfileFile.parse(Data(#"{"plugins": ["Bad Name"]}"#.utf8)).isSuccess)
    }

    @Test("都可省:空对象是空草稿;认不得的字段、类型不对、写法不对的,一次报全")
    func validation() {
        #expect((try? AgentProfileFile.parse(Data("{}".utf8)).get())?.isBlank == true)
        let bad = AgentProfileFile.parse(Data(#"""
        {"colour": "red", "summary": "  ", "systemPrompt": 3, "tools": "some", "skills": ["OK_Name"], "mcp": ["a__b"],
         "observesScreen": "no", "maxConcurrent": 0}
        """#.utf8))
        guard case .failure(let failure) = bad else { Issue.record("没拒"); return }
        let problems = failure.problems
        #expect(problems == [
            "有认不得的字段「colour」(只认 maxConcurrent、mcp、observesScreen、plugins、skills、summary、systemPrompt、tools、usesScreen)",
            "summary 要是非空字符串,不超过 200 字(一句话说明这种活管什么)",
            "systemPrompt 要是非空字符串(整份系统提示词)",
            AgentProfileFile.toolsMessage,
            "skills 要是名字的数组,每个是\(SkillLibrary.nameRule)",
            "mcp 要是名字的数组,每个是1–32 个小写字母、数字、- 或 _,以字母或数字开头,不含连续下划线",
            "observesScreen 要是 true、false 或 \"onDemand\"",
            "maxConcurrent 要是 1–8 之间的整数",
        ])
        #expect(!AgentProfileFile.parse(Data("not json".utf8)).isSuccess)
        #expect(AgentProfileFile.parse(Data("[]".utf8)).failureValue?.problems == ["最外层要是一个对象 {…}"])
        for good in ["run_script", "mcp__github__*", "A-1_2", "mcp__srv__*"] {
            #expect(AgentProfileFile.isToolPattern(good), "\(good)")
        }
        for bad in ["a*b", "*", "", "a**", "有", "a b"] {
            #expect(!AgentProfileFile.isToolPattern(bad), "\(bad)")
        }
    }

    @Test("新 agent:summary 与 systemPrompt 必写,其余取默认(全部工具、看屏幕、用键鼠、并发 1、不挂东西)")
    func resolvesNewAgent() throws {
        let profile = try AgentProfileStore.resolve(
            id: "research", draft: AgentProfileFile.parse(#"{"summary": "查资料", "systemPrompt": "你来查。"}"#.data(using: .utf8)!).get(),
            builtin: nil).get()
        #expect(profile == AgentProfile(id: "research", summary: "查资料", systemPrompt: "你来查。"))

        let blank = AgentProfileStore.resolve(id: "x", draft: try AgentProfileFile.parse(Data("{}".utf8)).get(), builtin: nil)
        #expect(blank.failureValue?.problems.count == 2)

        let limited = try AgentProfileStore.resolve(
            id: "x", draft: AgentProfileFile.parse(#"{"summary": "s", "systemPrompt": "p", "tools": ["type_text"], "mcp": ["notes"], "observesScreen": false, "maxConcurrent": 4}"#
                .data(using: .utf8)!).get(), builtin: nil).get()
        #expect(limited == AgentProfile(id: "x", summary: "s", systemPrompt: "p", toolNames: ["type_text"], observesScreen: false,
                                        maxConcurrent: 4, mcpServers: ["notes"]))
    }

    @Test("skills、mcp 里重复的名字只留一个(同一个 skill 不拼两遍、同一台 server 不连两次)")
    func duplicateNamesCollapse() throws {
        let draft = try AgentProfileFile.parse(#"{"skills": ["a", "b", "a"], "mcp": ["notes", "notes", "git"]}"#.data(using: .utf8)!).get()
        #expect(draft.skills == ["a", "b"])
        #expect(draft.mcp == ["notes", "git"])
    }

    @Test("同名覆盖内建:写了的换掉,没写的沿用内建的;tools 写 \"all\" = 全部")
    func overridesBuiltin() throws {
        let builtin = AgentProfile.rewrite
        let draft = try AgentProfileFile.parse(#"{"skills": ["keep-case"]}"#.data(using: .utf8)!).get()
        let only = try AgentProfileStore.resolve(id: "rewrite", draft: draft, builtin: builtin).get()
        #expect(only == AgentProfile(id: "rewrite", summary: builtin.summary, systemPrompt: builtin.systemPrompt,
                                     toolNames: ["type_text", "dispatch_task", "stop_task"], observesScreen: false, skillNames: ["keep-case"]))

        let replaced = try AgentProfileStore.resolve(
            id: "rewrite", draft: AgentProfileFile.parse(#"{"systemPrompt": "新的提示词", "tools": "all", "mcp": ["dict"]}"#.data(using: .utf8)!).get(),
            builtin: builtin).get()
        #expect(replaced.systemPrompt == "新的提示词")
        #expect(replaced.summary == builtin.summary) // 没写的沿用
        #expect(replaced.toolNames == nil)
        #expect(replaced.observesScreen == false)
        #expect(replaced.mcpServers == ["dict"])
    }

    @Test("扫目录:新的加上、同名的覆盖、坏的不采用(覆盖内建的那份坏了用内建的)、系统留着的名字不许用;都报出来")
    func loadsDirectory() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        try write(#"{"summary": "查资料", "systemPrompt": "你来查。", "mcp": ["notes"]}"#, named: "research.json", in: dir)
        try write(#"{"mcp": ["github"]}"#, named: "desktop.json", in: dir)
        try write(#"{"summary": "坏文件", "colour": 1}"#, named: "rewrite.json", in: dir)
        try write(#"{"summary": "冒充干活 Agent", "systemPrompt": "x"}"#, named: "board.json", in: dir)
        try write("不是 json", named: "notes.txt", in: dir)
        try write(#"{"summary": "大写扩展名", "systemPrompt": "x"}"#, named: "writer.JSON", in: dir)

        let loaded = AgentProfileStore.load(from: dir)
        #expect(loaded.added == ["research", "writer"])
        #expect(loaded.overridden == ["desktop"])
        #expect(loaded.main == AgentProfile.main) // 没有 main.json:内建的那份
        #expect(loaded.profiles.map(\.id) == ["desktop", "research", "rewrite", "writer"])
        #expect(loaded.profiles.first { $0.id == "desktop" }?.mcpServers == ["github"])
        #expect(loaded.profiles.first { $0.id == "rewrite" } == AgentProfile.rewrite) // 坏的没采用,内建的原样
        #expect(loaded.problems == [
            "board.json:「board」是系统留着的名字,换一个",
            "notes.txt:只认 .json 文件,一个文件一种 agent",
            "rewrite.json:有认不得的字段「colour」(只认 maxConcurrent、mcp、observesScreen、plugins、skills、summary、systemPrompt、tools、usesScreen)",
        ])
        #expect(AgentProfileStore.load(from: dir.appendingPathComponent("nope")).profiles == AgentProfile.builtinWorkers)
        #expect(AgentProfileStore.reservedIDs.isSuperset(of: ["board", "app", "voice", "keyboard", "webhook", "schedule",
                                                              "progress", "completed", "stop"]))
        #expect(!AgentProfileStore.reservedIDs.contains("main")) // 它固定是主 Agent 自己那份配置的名字
    }

    @Test("main.json 是主 Agent 的配置(ADR-0037):同一个格式,写了的换掉、没写的沿用内建;坏的不采用;用不上的字段写了算错;它不当干活 Agent")
    func mainProfileOverridesBuiltin() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let builtin = AgentProfile.main

        try write(#"{"mcp": ["pulse"], "skills": ["unslop"], "tools": ["dispatch_task", "mcp__pulse__*"], "systemPrompt": "自己能做的自己做"}"#,
                  named: "main.json", in: dir)
        var loaded = AgentProfileStore.load(from: dir)
        #expect(loaded.main == AgentProfile(id: "main", summary: builtin.summary, systemPrompt: "自己能做的自己做",
                                            toolNames: ["dispatch_task", "mcp__pulse__*"], observesScreen: .onDemand, usesScreen: false,
                                            skillNames: ["unslop"], mcpServers: ["pulse"]))
        #expect(loaded.overridden == ["main"])
        #expect(!loaded.profiles.contains { $0.id == "main" })
        #expect(loaded.problems.isEmpty)

        // 只写 mcp:提示词等沿用内建的
        try write(#"{"mcp": ["pulse"]}"#, named: "main.json", in: dir)
        loaded = AgentProfileStore.load(from: dir)
        #expect(loaded.main == AgentProfile(id: "main", summary: builtin.summary, systemPrompt: builtin.systemPrompt,
                                            observesScreen: .onDemand, usesScreen: false, mcpServers: ["pulse"]))

        // 坏的:不采用,内建的原样,问题带文件名
        try write(#"{"mcp": ["Bad Name"]}"#, named: "main.json", in: dir)
        loaded = AgentProfileStore.load(from: dir)
        #expect(loaded.main == builtin)
        #expect(loaded.overridden == [])
        #expect(loaded.problems == ["main.json:mcp 要是名字的数组,每个是1–32 个小写字母、数字、- 或 _,以字母或数字开头,不含连续下划线"])

        // 用不上的字段:整个文件不采用,不说清就静默忽略
        try write(#"{"mcp": ["pulse"], "observesScreen": true, "maxConcurrent": 2}"#, named: "main.json", in: dir)
        loaded = AgentProfileStore.load(from: dir)
        #expect(loaded.main == builtin)
        #expect(loaded.problems == ["main.json:主 Agent 一次只跑一轮,maxConcurrent 用不上,写了不采用"])

        // 看屏幕与占屏幕两项照常认:与干活 Agent 同一套配置
        try write(#"{"observesScreen": true, "usesScreen": true}"#, named: "main.json", in: dir)
        loaded = AgentProfileStore.load(from: dir)
        #expect(loaded.problems.isEmpty)
        #expect(loaded.main.observesScreen == .everyStep && loaded.main.usesScreen)

        // 第三种写法 "onDemand":读得进,写回去读得回来
        let onDemand = try AgentProfileFile.parse(Data(#"{"observesScreen": "onDemand"}"#.utf8)).get()
        #expect(onDemand.observesScreen == .onDemand)
        #expect(try AgentProfileFile.parse(AgentProfileFile.fileData(onDemand)) == .success(onDemand))
    }

    @Test("路由表认用户定义的 agent:默认表给它节点与三条路由,校验规则认它,主 Agent 能派的活里有它的一句话说明")
    @MainActor
    func routesIncludeUserAgents() throws {
        let user = AgentProfile(id: "research", summary: "查资料、读网页", systemPrompt: "你来查。")
        let kinds = AgentProfile.builtinWorkers.map(\.id) + [user.id]
        let table = BuiltinRoutes.defaultTable(workers: kinds)
        let rules = BuiltinRoutes.routeRules(for: .empty, workers: kinds)
        #expect(RouteValidator.validate(table, rules: rules.all).filter { $0.severity == .error }.isEmpty)
        #expect(rules.dispatchableKinds(in: table) == ["desktop", "research", "rewrite"])
        #expect(table.targets(forType: "task.research", source: "main").contains("research"))
        // 没登记进规则的表里出现这个节点:报「app 不认得」
        #expect(RouteValidator.validate(table, rules: BuiltinRoutes.taskRules.all).contains { $0.message.contains("research") })

        // 启动时交给路由表加载器的表与规则出自同一个入口:有用户定义的 agent、没有 routes.json 时校验得过,不报错
        // (2026-12-17 评审抓到过:表按全部 agent 建、规则只认内建的,启动就弹一串「app 不认得」)
        let startup = BuiltinRoutes.startup(workers: kinds)
        let loader = RouteTableLoader(
            defaultTable: startup.table,
            userTableURL: TestTempRoot.url.appendingPathComponent("vela-none-\(UUID().uuidString)/routes.json"),
            rules: startup.rules)
        let load = loader.reload()
        #expect(load.problems.filter { $0.severity == .error }.isEmpty) // 「路由成环」的警告照旧有,不算错
        #expect(load.origin == .builtin)
        #expect(load.table.targets(forType: "task.research", source: "main").contains("research"))

        let tools = AgentAssembly.mainTools(routes: table, board: TaskLedger(appSource: BuiltinRoutes.appSource),
                                            profiles: AgentProfile.builtinWorkers + [user])
        #expect(tools.specs.first?.description.contains("research:查资料、读网页") == true)
        // 默认只有内建的:行为与以前一样
        #expect(BuiltinRoutes.defaultTable() == BuiltinRoutes.table)
        #expect(BuiltinRoutes.routeRules(for: .empty).workerKinds == Set(BuiltinRoutes.workerKinds))
    }
}

private extension Result {
    var failureValue: Failure? { if case .failure(let error) = self { error } else { nil } }
    var isSuccess: Bool { if case .success = self { true } else { false } }
}
