import Combine
import EventCore
import Foundation

/// 「路由表」页的数据(ADR-0064 决定 10):生效的表、加载时报的问题、还能补什么清什么。写文件只经 `TriggerSources.editRoutes`
@MainActor
final class RouteSettingsModel: ObservableObject {
    @Published private(set) var load: RouteTableLoad?
    /// 缺的路由条数(0 = 不缺);文件不存在时是整份出厂表的条数
    @Published private(set) var missingRoutes = 0
    /// 表里写着、app 不认得的节点
    @Published private(set) var strangers: [String] = []
    /// 按钮没做成的原因;文件没动
    @Published private(set) var failures: [String] = []
    @Published private(set) var working = false

    private let loader: RouteTableLoader
    private let triggers: TriggerSources

    init(loader: RouteTableLoader, triggers: TriggerSources) {
        self.loader = loader
        self.triggers = triggers
    }

    var fileURL: URL? { loader.userTableURL }

    /// 重新看一遍文件(读盘放后台)
    func refresh() async {
        let (load, missing, strangers) = await Task.detached { [loader, triggers] in
            let rules = triggers.reloader.routeRules
            let url = loader.userTableURL
            let table = url.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(RouteTable.self, from: $0) }
            let exists = url.map(HomeSeed.exists) ?? false
            // 读不出的文件不给按钮:改的会是一份看不见的内容
            guard table != nil || !exists else { return (loader.lastLoad, 0, [String]()) }
            let missing = RouteEdits.filled(table, rules: rules).routes.count - (table?.routes.count ?? 0)
            return (loader.lastLoad, missing, table.map(rules.strangers) ?? [])
        }.value
        self.load = load
        missingRoutes = missing
        self.strangers = strangers
    }

    /// 补齐缺的路由(文件不存在就写出出厂的完整一份)
    func fill() async {
        await edit { RouteEdits.filled($0, rules: $1) }
    }

    /// 清掉不认得的节点与指向它们的路由
    func clean() async {
        await edit { table, rules in table.map { RouteEdits.cleaned($0, rules: rules) } }
    }

    private func edit(_ change: @escaping @Sendable (RouteTable?, TaskRouteRules) -> RouteTable?) async {
        working = true
        defer { working = false }
        switch await triggers.editRoutes(change) {
        case .success: failures = []
        case .failure(let error): failures = error.texts
        }
        await refresh()
    }
}
