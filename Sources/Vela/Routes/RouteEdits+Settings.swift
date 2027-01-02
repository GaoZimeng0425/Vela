import EventCore

/// 设置「路由表」页两个按钮要写成的表(ADR-0064 决定 9、10)
extension RouteEdits {
    /// 补齐缺的:系统自带的几类路由,加上一个字没提到的干活 Agent。没有表(文件不存在)就是出厂的完整一份
    static func filled(_ table: RouteTable?, rules: TaskRouteRules) -> RouteTable {
        let kinds = rules.workerKinds.sorted()
        guard let table else { return BuiltinRoutes.defaultTable(workers: kinds) }
        let completed = completingSystem(table)
        return adding(unmentioned(kinds, in: completed), to: completed)
    }

    /// 清掉 app 不认得的节点(对应的身份已经没有了,或名字写错了)与指向它们的路由
    static func cleaned(_ table: RouteTable, rules: TaskRouteRules) -> RouteTable {
        removing(Set(rules.strangers(in: table)), from: table)
    }
}
