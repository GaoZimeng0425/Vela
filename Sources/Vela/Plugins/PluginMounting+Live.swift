import AgentCore
import EventCore
import Foundation
import MCPServer
import SecretVault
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
    static func live(hub: EventHub, secrets: SecretMasker, keychain: ConfigSecrets, permissions: PermissionState,
                     chat: @escaping @Sendable (String) -> Void) -> PluginMounting {
        var parts = Parts(
            root: VelaHome.url("plugins"), home: FileManager.default.homeDirectoryForCurrentUser,
            environment: { await processEnvironment() },
            // 插件都是同一个来源,按类型(plugin.<插件>)分队:一个插件的大段正文只让它自己排队
            deliver: { await hub.submit($0, from: PluginRoutes.nodeID, lane: $0.type) },
            watch: { secrets.watch($0) }, unwatch: { secrets.unwatch($0) },
            secrets: keychain, agents: .live(),
            log: { DebugLog.write(secrets.redactForDisk($0)) },
            notice: chat,
            reveal: { await reveal($0, with: secrets) },
            screen: { await screen($0, with: secrets) },
            redact: { secrets.redactForDisk($0) },
            permissions: permissions)
        parts.received = { plugin, since in try? await hub.store?.tally(ofType: "plugin.\(plugin)", since: since) }
        return PluginMounting(parts)
    }

    /// 交给服务之前把参数里的密钥引用换成真值;缺一个就不交
    static func reveal(_ arguments: Data, with secrets: SecretMasker) async -> Result<Data, PluginRevealFailure> {
        let refs = SecretRef.all(in: String(decoding: arguments, as: UTF8.self))
        guard !refs.isEmpty else { return .success(arguments) }
        guard case .found(let values) = await secrets.values(of: refs),
              let decoded = try? JSONDecoder().decode(JSON.self, from: arguments),
              let filled = try? JSONEncoder().encode(decoded.mappingStrings { SecretRef.replacing(in: $0) { values[$0] } })
        else {
            return .failure(PluginRevealFailure(reason: "参数里的密钥已经不在了(Vela 重启过就会这样),没有做。请用户把密钥再说一遍。"))
        }
        return .success(filled)
    }

    /// 服务回的话是外来文字,走插件事件那一层:认出的密钥换成引用,字面的引用记号不作数
    static func screen(_ content: String, with secrets: SecretMasker) async -> String {
        let masked = await secrets.mask(SourceEvent(id: "", type: "plugin.reply", summary: "", body: .string(content)))
        if case .string(let text) = masked.body { return text }
        return content
    }
}
