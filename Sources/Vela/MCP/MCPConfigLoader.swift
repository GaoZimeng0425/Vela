import Darwin
import Foundation
import MCPServer

/// 一次读 mcp.json 的结果:现在生效的定义、它从哪来、这次发现的问题
struct MCPConfigLoad: Sendable {
    enum Origin: Sendable, Equatable {
        /// 没有这个文件:没有 server
        case none
        /// 文件,校验通过
        case file
        /// 文件读不出、权限不对、有错:沿用上一份有效的定义(启动时即「没有 server」)
        case previous
    }

    let config: MCPConfig
    let origin: Origin
    let problems: [String]
}

/// MCP server 定义(~/.vela/mcp.json)的读取,口径同 triggers.json:文件不在 = 没有 server;有错整份不采用、沿用上一份有效的。
///
/// 文件里有密钥(server 的环境变量、请求头里的 token):打开后对同一个 fd 查——是普通文件、属主是自己、权限只有自己能读写
/// (mode & 077 == 0)、不超过大小上限——再从这个 fd 读(RegularFile),查与读之间文件被换掉也读不到别的。
/// 符号链接按它指向的目标判。只有「文件不存在」(ENOENT)算没有;别的打不开算读不出,沿用上一份。
///
/// 每件任务开工时现读(改了下一件任务就生效,ADR-0018),所以不设监视器;几次读并发时在锁上排队
final class MCPConfigLoader: @unchecked Sendable {
    /// 配置文件的大小上限:几个 server 的定义远不到这么大,超了多半是放错了文件
    static let maxBytes = 256 * 1024

    let url: URL
    private let userID: uid_t
    private let lock = NSLock()
    private var lastValid = MCPConfig.empty

    /// userID:文件属主必须是它(测试可注入别的 uid 模拟「不是自己的文件」)
    init(url: URL, userID: uid_t = getuid()) {
        self.url = url
        self.userID = userID
    }

    /// 现在生效的定义
    var current: MCPConfig { lock.withLock { lastValid } }

    /// 配置文件名(提示里用)
    var fileName: String { url.lastPathComponent }

    /// 重新读 mcp.json;失败保留上一份有效的。启动时读一次,之后每件任务开工时各读一次
    func reload() -> MCPConfigLoad {
        let parsed: Result<MCPConfig, MCPConfigErrors>?
        switch read() {
        case .missing: parsed = nil
        case .rejected(let problem): parsed = .failure(MCPConfigErrors([problem]))
        case .content(let data):
            parsed = MCPConfig.parse(data).mapError { errors in MCPConfigErrors(errors.problems.map { "\(fileName):\($0)" }) }
        }
        return lock.withLock {
            switch parsed {
            case nil:
                lastValid = .empty
                return MCPConfigLoad(config: .empty, origin: .none, problems: [])
            case .failure(let errors)?:
                return MCPConfigLoad(config: lastValid, origin: .previous, problems: errors.problems)
            case .success(let config)?:
                lastValid = config
                return MCPConfigLoad(config: config, origin: .file, problems: [])
            }
        }
    }

    /// 设置页保存(ADR-0038):写出来的文本先按读的那一套过一遍,有问题不写;过了原子写(`ConfigFile.save`)。
    /// 写完由调用方重读(`MCPMounting.save`)
    func save(_ config: MCPConfig) throws(ConfigFileSaveError) {
        try ConfigFile.save({ try MCPConfig.fileData(config) }, to: url, problems: MCPConfig.problems(in:))
    }

    private enum ReadOutcome {
        case missing
        case rejected(String)
        case content(Data)
    }

    /// 打开 → 对同一 fd 查类型、属主、权限、大小 → 从同一 fd 读(RegularFile)
    private func read() -> ReadOutcome {
        let result = RegularFile.read(url, maxBytes: Self.maxBytes) { [fileName, userID, url] info in
            guard info.st_uid == userID else { return "\(fileName) 的属主不是当前用户,里面可能有密钥,不采用" }
            let mode = Int(info.st_mode) & 0o777
            guard mode & 0o077 == 0 else {
                return "\(fileName) 的权限是 \(String(mode, radix: 8)),里面可能有密钥,要改成只有自己能读写:chmod 600 \(url.path)"
            }
            return nil
        }
        switch result {
        case nil: return .missing
        case .success(let data)?: return .content(data)
        case .failure(let failure)?:
            switch failure {
            case .unreadable(let reason): return .rejected("\(fileName) 读不出(\(reason)),沿用上一份有效的定义")
            case .notRegular: return .rejected("\(fileName) 不是普通文件,不采用")
            case .tooLarge(let limit): return .rejected("\(fileName) 超过 \(limit / 1024) KiB,不采用")
            case .refused(let text): return .rejected(text)
            case .unwritable(let reason): return .rejected("\(fileName) 没有采用(\(reason)),沿用上一份有效的定义")  // 读的一侧不会出现写的失败
            }
        }
    }
}
