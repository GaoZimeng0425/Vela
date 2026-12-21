import Darwin
import Foundation

/// 一次读 hooks.json 的结果:现在生效的规则、它从哪来、这次发现的问题
struct HookConfigLoad: Sendable {
    enum Origin: Sendable, Equatable {
        /// 没有这个文件:没有钩子
        case none
        /// 文件,校验通过
        case file
        /// 文件读不出、有错:沿用上一份有效的规则(启动时即「没有钩子」)
        case previous
    }

    let config: HookConfig
    let origin: Origin
    let problems: [String]
    /// 规则是第几版:文件内容变了才换(挂着的钩子据此决定摘不摘)
    let generation: Int
}

/// 钩子规则(~/.vela/hooks.json)的读取,口径同 mcp.json:文件不在 = 没有钩子;有错整份不采用、沿用上一份有效的。
/// 里面不存密钥(server 的定义在 mcp.json),所以不查权限位,只要求文件是自己的:别的用户放一份就能让 Vela 按它调工具。
/// 每轮开头现读,不设监视器;几次读并发时在锁上排队
final class HookConfigLoader: @unchecked Sendable {
    /// 规则文件的大小上限:几条规则远不到这么大,超了多半是放错了文件
    static let maxBytes = 64 * 1024

    let url: URL
    private let userID: uid_t
    private let lock = NSLock()
    private var lastValid = HookConfig.empty
    private var fingerprint: Data?
    private var generation = 0

    /// userID:文件属主必须是它(测试可注入别的 uid 模拟「不是自己的文件」)
    init(url: URL, userID: uid_t = getuid()) {
        self.url = url
        self.userID = userID
    }

    /// 规则文件名(提示里用)
    var fileName: String { url.lastPathComponent }

    /// 现在生效的规则是第几版(不重读文件;自动重读有没有发生,看它动没动)
    var currentGeneration: Int {
        lock.withLock { generation }
    }

    /// 重新读 hooks.json;失败保留上一份有效的
    func reload() -> HookConfigLoad {
        let loaded = read()
        return lock.withLock {
            switch loaded {
            case .missing:
                lastValid = .empty
                bump(nil)
                return HookConfigLoad(config: .empty, origin: .none, problems: [], generation: generation)
            case .content(let data):
                let parsed = HookConfig.parse(data).mapError { errors in
                    HookConfigErrors(errors.problems.map { "\(fileName):\($0)" })
                }
                switch parsed {
                case .success(let config):
                    lastValid = config
                    bump(data)
                    return HookConfigLoad(config: config, origin: .file, problems: [], generation: generation)
                case .failure(let errors):
                    return HookConfigLoad(config: lastValid, origin: .previous, problems: errors.problems, generation: generation)
                }
            case .rejected(let problem):
                return HookConfigLoad(config: lastValid, origin: .previous, problems: [problem], generation: generation)
            }
        }
    }

    /// 设置页保存(ADR-0038):写出来的文本先按读的那一套过一遍,有问题不写;过了原子写(`ConfigFile.save`)。
    /// 写完由调用方重读(`HookMounting.save`)
    func save(_ config: HookConfig) throws(ConfigFileSaveError) {
        try ConfigFile.save({ try HookConfig.fileData(config) }, to: url, problems: HookConfig.problems(in:))
    }

    /// 内容变了才换代:没改文件时每轮开头重读,不因此把挂着的钩子摘了重挂
    private func bump(_ data: Data?) {
        guard data != fingerprint else { return }
        fingerprint = data
        generation += 1
    }

    private enum Loaded {
        case missing
        case content(Data)
        case rejected(String)
    }

    /// 打开 → 对同一个 fd 查类型、属主、大小 → 从同一个 fd 读(RegularFile)
    private func read() -> Loaded {
        let result = RegularFile.read(url, maxBytes: Self.maxBytes) { [fileName, userID] info in
            guard info.st_uid == userID else { return "\(fileName) 的属主不是当前用户,不采用" }
            return nil
        }
        switch result {
        case nil:
            return .missing
        case .success(let data)?:
            return .content(data)
        case .failure(let failure)?:
            switch failure {
            case .unreadable(let reason): return .rejected("\(fileName) 读不出(\(reason)),沿用上一份有效的规则")
            case .notRegular: return .rejected("\(fileName) 不是普通文件,不采用")
            case .tooLarge(let limit): return .rejected("\(fileName) 超过 \(limit / 1024) KiB,不采用")
            case .refused(let text): return .rejected(text)
            case .unwritable(let reason): return .rejected("\(fileName) 没有采用(\(reason))")  // 读的一侧不会出现写的失败
            }
        }
    }
}
