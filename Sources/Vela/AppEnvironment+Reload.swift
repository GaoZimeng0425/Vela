import Foundation

extension AppEnvironment {
    /// 对话窗口的 /reload(ADR-0031):MCP 断开重连、skill 重扫、干活 Agent 换 profile 与路由,不重启 app。
    /// 在跑的任务用开工时的配置跑完。返回一句给用户看的摘要
    @MainActor func reloadConfiguration() async -> String {
        let summary = await configReloader.reload()
        // 连 skill 一起重扫了:手机手里的候选作废(下一次取现读)
        phoneCommands.forgetSkills()
        return summary
    }
}
