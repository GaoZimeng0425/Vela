import EventCore
import Session
@testable import Vela

/// 测试里的「第二种身份」:用户自己定义的一种,只有打字与派活工具、不看屏幕
extension AgentProfile {
    static let writer = AgentProfile(
        id: "writer", summary: "按要求改写一段文字", systemPrompt: "你只做改写。",
        toolNames: ["type_text", MainAgentToolName.dispatchTask, MainAgentToolName.stopTask], observesScreen: false)
}

extension AgentProfile {
    /// 新装有的那几种加上它
    static let testWorkers = builtinWorkers + [writer]
}

extension BuiltinRoutes {
    static let testKinds = AgentProfile.testWorkers.map(\.id)
    static let testTable = defaultTable(workers: testKinds)
}
