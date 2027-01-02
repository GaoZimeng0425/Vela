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
    /// reload 只在这条队列上调(给了就断言;组装根给的是与路由表共用的重载队列,测试直接构造不给)
    let queue: DispatchQueue?
    private let userID: uid_t
    private let lock = NSLock()
    private var lastValid = TriggerConfig.empty
    private var adopted = false

    /// userID:文件属主必须是它(测试可注入别的 uid 模拟「不是自己的文件」)
    init(url: URL, userID: uid_t = getuid(), queue: DispatchQueue? = nil) {
        self.url = url
        self.userID = userID
        self.queue = queue
    }

    /// 现在生效的配置
    var current: TriggerConfig { lock.withLock { lastValid } }

    /// `current` 说了算没有:读到过一份能用的文件(或确认没有文件)。没有时它只是个占位的空配置
    var isAuthoritative: Bool { lock.withLock { adopted } }

    /// 配置文件名(提示里用)
    var fileName: String { url.lastPathComponent }

    /// 重新读配置文件;失败保留上一份有效的。启动时调一次就是初次加载。
    /// admitting:新配置能否采用,返回问题(空 = 能);只对读出且校验通过的新配置调用,在锁外调用
    /// (回调里可以读本加载器的 `current`)。几次 reload 并发时以最后提交的为准——调用方照文档在串行队列上调。
    @discardableResult
    func reload(admitting: (TriggerConfig) -> [String]) -> TriggerConfigLoad {
        if let queue { dispatchPrecondition(condition: .onQueue(queue)) }
        let parsed: Result<TriggerConfig, TriggerConfigErrors>?
        switch read() {
        case .missing: parsed = nil
        case .rejected(let problem): parsed = .failure(TriggerConfigErrors([problem]))
        case .content(let data):
            parsed = TriggerConfig.parse(data).mapError { errors in TriggerConfigErrors(errors.problems.map { "\(fileName):\($0)" }) }
        }
        var refused: [String] = []
        if case .success(let config)? = parsed { refused = admitting(config) }
        return lock.withLock {
            switch parsed {
            case nil:
                lastValid = .empty
                adopted = true
                return TriggerConfigLoad(config: .empty, origin: .none, problems: [])
            case .failure(let errors)?:
                return rejected(errors.problems)
            case .success(let config)?:
                guard refused.isEmpty else { return rejected(refused) }
                lastValid = config
                adopted = true
                return TriggerConfigLoad(config: config, origin: .file, problems: [])
            }
        }
    }

    /// 设置页保存(ADR-0035):写出来的文本先按读的那一套过一遍,有问题不写;过了原子写(600,`RegularFile.write`)。
    /// 只在 reload 那条队列上调。写完由调用方重新 `reload`(它换规则、报结果)。
    /// 符号链接照读的一侧办——读按链接指向的目标判,写也写到那个目标,链接留着(dotfiles 链过来的配置不会被换成普通文件)
    func save(_ config: TriggerConfig) throws(TriggerConfigSaveError) {
        if let queue { dispatchPrecondition(condition: .onQueue(queue)) }
        let data: Data
        do {
            data = try TriggerConfig.fileData(config)
        } catch {
            throw .unwritable("配置写不成文件:\(error.localizedDescription)")
        }
        if case .failure(let errors) = TriggerConfig.parse(data) { throw .refused(errors.problems) }
        // 读的一侧超了上限整份不采用,这样的文件不能写出去
        guard data.count <= Self.maxBytes else {
            throw .refused(["\(fileName) 会超过 \(Self.maxBytes / 1024) KiB,没有写:任务说明缩短些,或删掉几条"])
        }
        do {
            try RegularFile.write(data, to: url.resolvingSymlinksInPath())
        } catch let failure as RegularFile.Failure {
            throw .unwritable(Self.describe(failure))
        } catch {
            throw .unwritable(error.localizedDescription)
        }
    }

    private static func describe(_ failure: RegularFile.Failure) -> String {
        if case .unwritable(let reason) = failure { return reason }
        return "\(failure)"
    }

    private enum ReadOutcome {
        case missing
        case rejected(String)
        case content(Data)
    }

    /// 打开 → 对同一 fd 查类型、属主、权限、大小 → 从同一 fd 读(RegularFile)
    private func read() -> ReadOutcome {
        let result = RegularFile.read(url, maxBytes: Self.maxBytes) { [fileName, userID, url] info in
            guard info.st_uid == userID else { return "\(fileName) 的属主不是当前用户,里面有 webhook 密钥,不采用" }
            let mode = Int(info.st_mode) & 0o777
            guard mode & 0o077 == 0 else {
                return "\(fileName) 的权限是 \(String(mode, radix: 8)),里面有 webhook 密钥,要改成只有自己能读写:chmod 600 \(url.path)"
            }
            return nil
        }
        switch result {
        case nil: return .missing
        case .success(let data)?: return .content(data)
        case .failure(let failure)?:
            switch failure {
            case .unreadable(let reason): return .rejected("\(fileName) 读不出(\(reason)),沿用上一份有效的配置")
            case .notRegular: return .rejected("\(fileName) 不是普通文件,不采用")
            case .tooLarge(let limit): return .rejected("\(fileName) 超过 \(limit / 1024) KiB,不采用")
            case .refused(let text): return .rejected(text)
            case .unwritable(let reason): return .rejected("\(fileName) 没有采用(\(reason)),沿用上一份有效的配置") // 读的一侧不会出现写的失败
            }
        }
    }

    /// 在锁内调用
    private func rejected(_ problems: [String]) -> TriggerConfigLoad {
        TriggerConfigLoad(config: lastValid, origin: .previous, problems: problems)
    }
}
