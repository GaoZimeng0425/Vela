import EventCore
import Foundation
import Testing
import TestTempRoot
@testable import Vela

/// 插件在事件表里的那几行(插件设计 d.4):默认表带着;用户表没提插件时补上
@Suite("PluginRoutes", .timeLimit(.minutes(5)))
struct PluginRoutesTests {
    private let rules = BuiltinRoutes.taskRules

    /// 默认表里去掉插件的那几行 = 插件出现之前用户抄走的表
    private static var withoutPlugins: RouteTable {
        var table = BuiltinRoutes.table
        table.nodes[PluginRoutes.nodeID] = nil
        for (id, node) in table.nodes {
            table.nodes[id] = NodeDeclaration(consumes: node.consumes.filter { !isPlugin($0) },
                                              produces: node.produces.filter { !isPlugin($0) })
        }
        table.routes.removeAll { isPlugin($0.from) }
        return table
    }

    private static func isPlugin(_ pattern: String) -> Bool {
        ["plugin.", "action.", "outcome."].contains { pattern.hasPrefix($0) }
    }

    private func load(_ table: RouteTable) throws -> RouteTableLoad {
        let url = TestTempRoot.url.appendingPathComponent("routes-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try JSONEncoder().encode(table).write(to: url)
        return RouteTableLoader(defaultTable: BuiltinRoutes.table, userTableURL: url, rules: rules.all,
                                completing: PluginRoutes.completing).reload()
    }

    @Test("默认表:报的事到主 Agent,动作到插件节点,失败与查到的内容两类 Agent 都收得到,做成了只记录")
    func builtin() {
        let table = BuiltinRoutes.table
        #expect(!RouteValidator.validate(table, rules: rules.all).contains { $0.severity == .error })
        #expect(table.targets(forType: "plugin.slack", source: "plugin") == ["main"])
        #expect(table.targets(forType: "action.slack.reply", source: "main") == ["plugin"])
        for type in ["outcome.failed.slack.reply", "outcome.answered.slack.list"] {
            #expect(Set(table.targets(forType: type, source: "plugin")) == Set(["main"] + BuiltinRoutes.workerKinds))
            #expect(table.declares(node: "plugin", produces: type) == true)
        }
        #expect(table.targets(forType: "outcome.completed.slack.reply", source: "plugin").isEmpty)
        for agent in ["main", "desktop", "rewrite"] {
            #expect(table.declares(node: agent, produces: "action.slack.reply") == true)
        }
    }

    @Test("用户表完全没提插件:整份补上,报的事收得到,动作两头的路通")
    func completesUserTable() throws {
        let old = Self.withoutPlugins
        #expect(old.targets(forType: "plugin.slack", source: "plugin").isEmpty)
        let load = try load(old)
        #expect(load.origin == .user && load.completed)
        #expect(load.table.targets(forType: "plugin.slack", source: "plugin") == ["main"])
        #expect(load.table.targets(forType: "action.slack.reply", source: "desktop") == ["plugin"])
        #expect(load.table.targets(forType: "outcome.failed.slack.reply", source: "plugin").contains("desktop"))
    }

    @Test("提了一个字就照用户写的来,不补")
    func leavesMentioningTable() throws {
        var table = Self.withoutPlugins
        table.nodes[PluginRoutes.nodeID] = NodeDeclaration(produces: ["plugin.*"])
        table.nodes["main"]?.consumes.append("plugin.*")
        table.routes.append(Route(from: "plugin.slack", to: "main"))
        let load = try load(table)
        #expect(load.origin == .user && !load.completed)
        #expect(load.table == table)
    }

    @Test("只写了路由、没写节点的也算提过,不补", arguments: ["plugin.slack", "action.slack.reply", "outcome.failed.*"])
    func routeAloneCounts(pattern: String) {
        var table = Self.withoutPlugins
        table.routes.append(Route(from: pattern, to: "main"))
        #expect(PluginRoutes.completing(table) == table)
    }

    @Test("用户表里没有的干活 Agent 不补路由")
    func onlyKnownWorkers() {
        var table = Self.withoutPlugins
        table.nodes["rewrite"] = nil
        table.routes.removeAll { $0.to == "rewrite" }
        let completed = PluginRoutes.completing(table)
        #expect(!completed.routes.contains { $0.to == "rewrite" })
        #expect(completed.targets(forType: "outcome.failed.a.b", source: "plugin") == ["main"] + BuiltinRoutes.workerKinds.filter { $0 != "rewrite" })
    }

    @Test("插件直通给干活 Agent 与 Webhook 直通同一套规则;节点名 plugin 不许拿来当 agent")
    func directRule() {
        var table = BuiltinRoutes.table
        table.nodes["desktop"]?.produces.removeAll { $0 == "task.desktop" }
        table.routes.append(Route(from: "plugin.slack", to: "desktop"))
        #expect(rules.directWorkerProduces(table).contains { $0.message.hasPrefix("干活 Agent desktop 有插件直通给它") })
        #expect(AgentProfileStore.reservedIDs.contains(PluginRoutes.nodeID))
    }
}
