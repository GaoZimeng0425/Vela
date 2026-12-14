import EventCore

extension TriggerConfig {
    /// 当前路由表接不接得住这份入口配置(2026-12-14 拍板「整体不采用」):每个 webhook、定时项的事件类型,
    /// 入口节点要在表里声明产出它、且至少有一条路由。接不住就返回提示(交给 TriggerConfigLoader.reload 的 admitting),
    /// 这份入口配置整体不采用——不会出现配上了却到点只记日志的入口,也不会为了接新入口把用户表换掉、让直通配置失效。
    /// 只查入口相关的这一条:路由表的其余规则与入口配置无关,当前表加载时已经查过。
    func routeGaps(in table: RouteTable, tableName: String) -> [String] {
        entryTypes.sorted { $0.key < $1.key }.flatMap { entry, types in
            types.compactMap { type -> String? in
                if table.declares(node: entry, produces: type) != true {
                    return "新入口 \(type) 在你的 \(tableName) 里没有入口节点:先在 nodes 里给 \(entry) 声明产出它、再加路由"
                }
                if table.targets(forType: type, source: entry).isEmpty {
                    return "新入口 \(type) 在你的 \(tableName) 里没有去处,先给它加路由"
                }
                return nil
            }
        }
    }
}
