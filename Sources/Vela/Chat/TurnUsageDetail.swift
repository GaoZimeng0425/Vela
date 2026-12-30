import Foundation
import Observation

/// 本轮用量的明细点开着哪一条回复(ADR-0059 第二批b),一次只开一张。
/// 单放一个文件、不引 AgentCore:那边有个 `Observation` 类型会遮住同名系统模块,`@Observable` 展开要用它。
/// 记在对象里:列表里带那一粒的行各自读它,别的行不跟着重算
@MainActor
@Observable
final class TurnUsageDetail {
    var openID: Int?

    func toggle(_ id: Int) { openID = openID == id ? nil : id }

    func close() { openID = nil }
}
