import Foundation

/// 请求尾部的现画状态(状态块;ADR-0024 4.3 第 6 条):每一步发请求前现画一份,经 `ModelRequest.runtimeContext`
/// 沉到请求尾部——不进历史、不占压缩预算,永远只有现画的这一份。
/// 屏幕类 agent 用 `ContextState`(已知应用、前台轨迹、已发现元素);主 Agent 用在途任务表。
/// 返回空串 = 这一步不带。
public protocol RuntimeContextProviding: Sendable {
    func render() async -> String
}

extension ContextState: RuntimeContextProviding {}
