import Foundation

/// API key 解析(绝不落仓库/日志)。
public enum APIKeys {
    /// 依序:进程环境变量 → `~/.zshrc` 里 `export ZAI_API_KEY="..."`(Finder 启动无环境时兜底)。
    /// `zshrcPath` 参数化:单测注入临时文件,绝不把真 key 带进测试输出。
    public static func resolveZAI(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        zshrcPath: String = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".zshrc").path
    ) -> String? {
        if let key = environment["ZAI_API_KEY"], !key.isEmpty { return key }
        guard let content = try? String(contentsOfFile: zshrcPath, encoding: .utf8) else { return nil }
        for line in content.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("export"), trimmed.contains("ZAI_API_KEY") else { continue }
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
