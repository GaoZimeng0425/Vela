import EventCore
import Foundation
import Session

/// 干活 Agent 增减时改 routes.json(ADR-0064 决定 9)。认「新的」「删掉的」靠一份记录(`routed-agents`,一行一个名字):
/// 记着的 = 路由已经处理过的自定义 agent。新的(不在记录里)补上路由;记录里有、文件没了的摘掉路由。
/// 记着的不再补——用户从表里删掉它的路由,不会被写回来
struct RouteSync: Sendable {
    let home: URL
    static let recordName = "routed-agents"

    private var routesURL: URL { home.appendingPathComponent("routes.json") }
    private var recordURL: URL { home.appendingPathComponent(Self.recordName) }

    /// 身份文件定义的那些(外部 agent 在代码里,它们的路由由迁移与设置页补)
    static func custom(_ kinds: [String]) -> Set<String> {
        Set(kinds).subtracting(AgentProfile.externalWorkers.map(\.id))
    }

    /// `agents/` 里有文件、但没读进来的名字(文件写错了):节点照认,只是派不到,不连累整张表。
    /// 目录列不出来时不知道谁还在,记着的都照认(也就不会去摘)
    func dormant(_ kinds: [String]) -> Set<String> {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent("agents").path)
        } catch CocoaError.fileReadNoSuchFile {
            names = []
        } catch {
            return recorded.subtracting(kinds)
        }
        let ids = names.filter { $0.hasSuffix(".json") }.map { ($0 as NSString).deletingPathExtension }
        return Set(ids.filter { TriggerConfig.isValidName($0) && !AgentProfileStore.reservedIDs.contains($0) })
            .subtracting(kinds + [AgentProfile.mainID])
    }

    func record(_ ids: Set<String>) throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data(ids.sorted().map { $0 + "\n" }.joined().utf8).write(to: recordURL, options: .atomic)
    }

    var recorded: Set<String> {
        let text = (try? String(contentsOf: recordURL, encoding: .utf8)) ?? ""
        return Set(text.split(separator: "\n").map(String.init))
    }

    /// `kinds`:现在认得的全部干活 Agent。表不存在、读不出或改完仍过不了校验时什么都不动,下次再来
    func run(kinds: [String]) {
        guard let data = try? Data(contentsOf: routesURL),
              let table = try? JSONDecoder().decode(RouteTable.self, from: data) else { return }
        let before = recorded
        let dormant = dormant(kinds)
        let gone = before.subtracting(kinds).subtracting(dormant)
        let new = Self.custom(kinds).subtracting(before)
        let removed = RouteEdits.removing(gone, from: table)
        let next = RouteEdits.adding(RouteEdits.unmentioned(new.sorted(), in: removed), to: removed)
        do {
            if next != table {
                let rules = BuiltinRoutes.routeRules(for: .empty, workers: kinds, dormant: dormant)
                let errors = RouteValidator.validate(next, rules: rules.all).filter { $0.severity == .error }
                guard errors.isEmpty else {
                    DebugLog.write("routes.json 没跟着改(改完仍有错:\(errors[0].message))")
                    return
                }
                try RouteFile.write(next, to: routesURL)
                DebugLog.write("routes.json 已跟着干活 Agent 改写:加上 \(new.sorted()),摘掉 \(gone.sorted())")
            }
            let after = before.subtracting(gone).union(new)
            if after != before { try record(after) }
        } catch {
            DebugLog.write("routes.json 没跟着改:\(error)")
        }
    }
}
