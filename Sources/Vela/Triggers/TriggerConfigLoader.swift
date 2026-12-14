import Foundation

/// 一次读入口配置的结果:现在生效的配置、它从哪来、这次发现的问题
struct TriggerConfigLoad: Sendable, Equatable {
    enum Origin: Sendable, Equatable {
        /// 没有配置文件:没有任何 webhook、定时
        case none
        /// 配置文件,校验通过
        case file
        /// 配置文件读不出、权限不对或有错,沿用上一份有效的配置(启动时即「没有」)
        case previous
    }

    let config: TriggerConfig
    let origin: Origin
    let problems: [String]
}

/// 入口配置的读取(口径同路由表,ADR-0023 第 8 条):文件不在 = 空配置;有错整份不采用、沿用上一份有效的并提示。
/// 文件里有 webhook 密钥,权限必须是 600(只有自己能读写),否则不采用(2026-12-14 拍板)。
final class TriggerConfigLoader: @unchecked Sendable {
    let url: URL
    private let lock = NSLock()
    private var lastValid = TriggerConfig.empty

    init(url: URL) {
        self.url = url
    }

    /// 现在生效的配置
    var current: TriggerConfig { lock.withLock { lastValid } }

    /// 配置文件名(提示里用)
    var fileName: String { url.lastPathComponent }

    /// 重新读配置文件;失败保留上一份有效的。启动时调一次就是初次加载。
    @discardableResult
    func reload() -> TriggerConfigLoad {
        lock.withLock {
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            guard let attributes else {
                lastValid = .empty
                return TriggerConfigLoad(config: .empty, origin: .none, problems: [])
            }
            let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
            if mode & 0o077 != 0 {
                return rejected(["\(fileName) 的权限是 \(String(mode & 0o777, radix: 8)),里面有 webhook 密钥,"
                                 + "要改成只有自己能读写:chmod 600 \(url.path)"])
            }
            guard let data = try? Data(contentsOf: url) else { return rejected(["\(fileName) 读不出"]) }
            switch TriggerConfig.parse(data) {
            case .success(let config):
                lastValid = config
                return TriggerConfigLoad(config: config, origin: .file, problems: [])
            case .failure(let errors):
                return rejected(errors.problems.map { "\(fileName):\($0)" })
            }
        }
    }

    /// 在锁内调用
    private func rejected(_ problems: [String]) -> TriggerConfigLoad {
        TriggerConfigLoad(config: lastValid, origin: .previous, problems: problems)
    }
}
