import EventCore
import Foundation

extension HomeSeed {
    /// 从这一版起 routes.json 是唯一的路由来源
    static let routesVersion = 2

    private struct InvalidRoutes: Error, CustomStringConvertible {
        let first: String
        var description: String { "routes.json 校验不过,没有改写:\(first)" }
    }

    /// 没有 routes.json 就按现在的身份清单写出完整的一份;已有的补上原先运行时补的那几类,写过的行不动。
    /// 读不出或校验不过就抛错:文件不动、版本不记,下次启动再试
    static let routes = Step(name: "routes") { home, recorded in
        guard recorded < routesVersion else { return }
        let url = home.appendingPathComponent("routes.json")
        let kinds = AgentProfileStore.load(from: home.appendingPathComponent("agents", isDirectory: true)).profiles.map(\.id)
        let sync = RouteSync(home: home)
        let existing: RouteTable? = exists(url)
            ? try JSONDecoder().decode(RouteTable.self, from: Data(contentsOf: url)) : nil
        let table = existing.map(RouteEdits.completingSystem) ?? BuiltinRoutes.defaultTable(workers: kinds)
        let rules = BuiltinRoutes.routeRules(for: .empty, workers: kinds, dormant: sync.dormant(kinds))
        if let error = RouteValidator.validate(table, rules: rules.all).first(where: { $0.severity == .error }) {
            throw InvalidRoutes(first: error.message)
        }
        if table != existing { try RouteFile.write(table, to: url, backup: RouteFile.seedBackupName) }
        try sync.record(RouteSync.custom(kinds))
    }
}
