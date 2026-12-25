import EventCore
import Foundation
import MCPServer
import Session

extension PluginMounting {
    /// 给插件进程的基本环境变量:只有这几个,不继承 Vela 自己的(设计 e.2)
    static func processEnvironment() async -> [String: String] {
        let own = ProcessInfo.processInfo.environment
        var environment = own.filter { ["HOME", "USER", "LOGNAME", "TMPDIR", "SHELL", "LANG"].contains($0.key) }
        environment["PATH"] = await LoginShellPath.shared.path(inheriting: own)
        return environment
    }

    /// 组装根用的接线
    static func live(hub: EventHub, secrets: SecretMasker, chat: @escaping @Sendable (String) -> Void) -> PluginMounting {
        PluginMounting(Parts(
            root: VelaHome.url("plugins"), home: FileManager.default.homeDirectoryForCurrentUser,
            environment: { await processEnvironment() },
            deliver: { await hub.submit($0, from: PluginRoutes.nodeID) },
            watch: { secrets.watch($0) }, unwatch: { secrets.unwatch($0) },
            log: { DebugLog.write(secrets.redactForDisk($0)) },
            notice: chat))
    }
}
