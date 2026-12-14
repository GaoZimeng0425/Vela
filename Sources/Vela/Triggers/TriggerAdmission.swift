import EventCore

extension TriggerConfig {
    /// 当前路由表接不接得住这份入口配置(2026-12-14 拍板「整体不采用」):每个 webhook、定时项的事件类型,
    /// 入口节点要在表里声明产出它、且至少有一条路由。接不住就返回提示(交给 TriggerConfigLoader.reload 的 admitting),
    /// 这份入口配置整体不采用——不会出现配上了却到点只记日志的入口,也不会为了接新入口把用户表换掉、让直通配置失效。
    /// 判定就是路由校验的规则 4(TaskRouteRules.entryGaps),只换提示的说法;其余规则与入口配置无关,当前表加载时已查过。
    func routeGaps(in table: RouteTable, tableName: String) -> [String] {
        BuiltinRoutes.routeRules(for: self).entryGaps(table).map { gap in
            switch gap.missing {
            case .declaration: "新入口 \(gap.type) 在你的 \(tableName) 里没有入口节点:先在 nodes 里给 \(gap.entry) 声明产出它"
            case .route: "新入口 \(gap.type) 在你的 \(tableName) 里没有去处,先给它加路由"
            }
        }
    }
}
