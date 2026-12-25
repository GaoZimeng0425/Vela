import EventCore
import Foundation

/// 一个插件里的一个 `services` 进程:令牌一个进程一把
struct PluginProcessID: Sendable, Hashable {
    let plugin: String
    let service: String
}

/// 交给服务做的一件动作
struct PluginJob: Sendable, Equatable {
    /// 动作号,回结果时原样带上
    let number: String
    let name: String
    /// 参数的 JSON 原文:原样交出去,不经过解码再编码(大整数不丢精度)
    let arguments: Data
}

/// /events 入口对面记动作的那一方
protocol PluginActionExchange: Sendable {
    /// 领一件;没有就等到 `waiting` 为止。一件只交出去一次。任务被取消(对方断开)要马上返回
    func next(for process: PluginProcessID, waiting: Duration) async -> PluginJob?
    /// 服务回结果。nil = 没有这件,或不是交给它的
    func report(_ number: String, from process: PluginProcessID, ok: Bool, content: String) async -> IntakeOutcome?
}

/// 入口看到的服务动静:「已接入」靠它判(插件设计接口第 2 节)
enum PluginPresence: Sendable, Equatable {
    /// 领动作的 GET 挂上了
    case holding(PluginProcessID)
    /// 那条 GET 结束了(回过包、对方断开或令牌作废)
    case released(PluginProcessID)
    /// 带着令牌交来了一条合规的 POST
    case posted(PluginProcessID)
}
