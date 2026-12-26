import Synchronization

/// 每个插件最近打印的几行,只在内存里。进来的字已经抹过密钥与敏感参数
final class PluginLogs: Sendable {
    static let limit = 30
    /// 一行最多留这么多字
    static let width = 2000

    private let lines = Mutex<[String: [String]]>([:])

    func append(_ line: String, to plugin: String) {
        let kept = String(line.prefix(Self.width))
        lines.withLock { $0[plugin] = Array(($0[plugin, default: []] + [kept]).suffix(Self.limit)) }
    }

    func lines(of plugin: String) -> [String] {
        lines.withLock { $0[plugin] ?? [] }
    }

    func forget(_ plugin: String) {
        lines.withLock { $0[plugin] = nil }
    }
}
