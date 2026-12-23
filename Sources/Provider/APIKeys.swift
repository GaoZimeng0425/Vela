import Foundation

/// API key 解析(绝不落仓库/日志)。
public enum APIKeys {
    /// 模型 key 的环境变量名
    public static let zaiVariable = "ZAI_API_KEY"

    /// 这个进程用的模型 key。第一次用到时取出,随即从进程环境里删掉(见 `takeZAI`);整个进程只取这一次,
    /// 装配根与自检谁先用都拿到同一个——产品代码一律用它,不要自己再取
    public static let zai: String? = takeZAI()

    /// 取出 key 并把它从本进程的环境里删掉。Vela 起的子进程(模型跑的命令、挂钩、本地 MCP server)都继承这份环境,
    /// 留着的话模型让跑一句 `env` 就读到了(ADR-0040 第 2 节)。从源头拿掉,不靠每个起进程的地方各自剔。
    /// 挡的是继承:Vela 启动那一刻的环境系统另存着一份,删不掉,同一用户的进程用 `ps eww` 或 `sysctl`(`KERN_PROCARGS2`)仍读得到
    static func takeZAI(
        zshrcPath: String = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".zshrc").path
    ) -> String? {
        let key = resolveZAI(zshrcPath: zshrcPath)
        unsetenv(zaiVariable)
        return key
    }

    /// 依序:进程环境变量 → `~/.zshrc` 里 `export ZAI_API_KEY="..."`(Finder 启动无环境时兜底)。
    /// `zshrcPath` 参数化:单测注入临时文件,绝不把真 key 带进测试输出。
    static func resolveZAI(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        zshrcPath: String = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".zshrc").path
    ) -> String? {
        if let key = environment[zaiVariable], !key.isEmpty { return key }
        guard let content = try? String(contentsOfFile: zshrcPath, encoding: .utf8) else { return nil }
        for line in content.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("export"), trimmed.contains(zaiVariable) else { continue }
            let parts = trimmed.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let value = parts[1]
                .trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if !value.isEmpty { return value }
        }
        return nil
    }
}
