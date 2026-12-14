import Darwin
import Foundation

/// 一次读入口配置的结果:现在生效的配置、它从哪来、这次发现的问题
struct TriggerConfigLoad: Sendable, Equatable {
    enum Origin: Sendable, Equatable {
        /// 没有配置文件:没有任何 webhook、定时
        case none
        /// 配置文件,校验通过且路由表接得住
        case file
        /// 配置文件读不出、权限不对、有错,或路由表接不住新入口:沿用上一份有效的配置(启动时即「没有」)
        case previous
    }

    let config: TriggerConfig
    let origin: Origin
    let problems: [String]
}

/// 入口配置的读取(口径同路由表,ADR-0023 第 8 条):文件不在 = 空配置;有错整份不采用、沿用上一份有效的并提示。
///
/// 文件里有 webhook 密钥(2026-12-14 拍板):打开后对同一个 fd 查——是普通文件、属主是自己、权限只有自己能读写
/// (mode & 077 == 0)、不超过大小上限——再从这个 fd 读,查与读之间文件被换掉也读不到别的。
/// 符号链接按它指向的目标判(dotfiles 链到 600 的文件可用;链接本身 600、目标 644 照样拒)。
/// 只有「文件不存在」(ENOENT)算没有配置;别的打不开(没权限等)算读不出,沿用上一份并提示。
///
/// 新配置还要过 `admitting` 这一关(调用方给:当前路由表在新入口清单下接不接得住,2026-12-14 拍板「整体不采用」):
/// 接不住就整份不采用,入口与路由表都沿用上一份有效的组合。
/// 调用约定(接线时照办):入口配置与路由表的重载在同一条串行队列上做;换路由表的规则用 `current` 现取,
/// 不拿回调里带来的那份——两边乱序时不会装上过时的组合。
final class TriggerConfigLoader: @unchecked Sendable {
    /// 配置文件的大小上限:几个入口项的说明文字远不到这么大,超了多半是放错了文件
    static let maxBytes = 256 * 1024

    let url: URL
    private let userID: uid_t
    private let lock = NSLock()
    private var lastValid = TriggerConfig.empty

    /// userID:文件属主必须是它(测试可注入别的 uid 模拟「不是自己的文件」)
    init(url: URL, userID: uid_t = getuid()) {
        self.url = url
        self.userID = userID
    }

    /// 现在生效的配置
    var current: TriggerConfig { lock.withLock { lastValid } }

    /// 配置文件名(提示里用)
    var fileName: String { url.lastPathComponent }

    /// 重新读配置文件;失败保留上一份有效的。启动时调一次就是初次加载。
    /// admitting:新配置能否采用,返回问题(空 = 能);只对读出且校验通过的新配置调用
    @discardableResult
    func reload(admitting: (TriggerConfig) -> [String] = { _ in [] }) -> TriggerConfigLoad {
        lock.withLock {
            let data: Data
            switch read() {
            case .missing:
                lastValid = .empty
                return TriggerConfigLoad(config: .empty, origin: .none, problems: [])
            case .rejected(let problem):
                return rejected([problem])
            case .content(let content):
                data = content
            }
            switch TriggerConfig.parse(data) {
            case .success(let config):
                let refused = admitting(config)
                guard refused.isEmpty else { return rejected(refused) }
                lastValid = config
                return TriggerConfigLoad(config: config, origin: .file, problems: [])
            case .failure(let errors):
                return rejected(errors.problems.map { "\(fileName):\($0)" })
            }
        }
    }

    private enum ReadOutcome {
        case missing
        case rejected(String)
        case content(Data)
    }

    /// 打开 → 对同一 fd 查类型、属主、权限、大小 → 从同一 fd 读
    private func read() -> ReadOutcome {
        // O_NONBLOCK:路径上要是个 FIFO,open 不挂住;O_NOCTTY:是终端设备也不接管
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOCTTY)
        guard fd >= 0 else {
            let code = errno
            if code == ENOENT { return .missing }
            return .rejected("\(fileName) 读不出(\(String(cString: strerror(code)))),沿用上一份有效的配置")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            return .rejected("\(fileName) 读不出(\(String(cString: strerror(errno)))),沿用上一份有效的配置")
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            return .rejected("\(fileName) 不是普通文件,不采用")
        }
        guard info.st_uid == userID else {
            return .rejected("\(fileName) 的属主不是当前用户,里面有 webhook 密钥,不采用")
        }
        let mode = Int(info.st_mode) & 0o777
        guard mode & 0o077 == 0 else {
            return .rejected("\(fileName) 的权限是 \(String(mode, radix: 8)),里面有 webhook 密钥,"
                             + "要改成只有自己能读写:chmod 600 \(url.path)")
        }
        guard info.st_size <= Self.maxBytes else {
            return .rejected("\(fileName) 超过 \(Self.maxBytes / 1024) KiB,不采用")
        }
        do {
            let data = try handle.read(upToCount: Self.maxBytes + 1) ?? Data()
            guard data.count <= Self.maxBytes else { return .rejected("\(fileName) 超过 \(Self.maxBytes / 1024) KiB,不采用") }
            return .content(data)
        } catch {
            return .rejected("\(fileName) 读不出(\(error.localizedDescription)),沿用上一份有效的配置")
        }
    }

    /// 在锁内调用
    private func rejected(_ problems: [String]) -> TriggerConfigLoad {
        TriggerConfigLoad(config: lastValid, origin: .previous, problems: problems)
    }
}
