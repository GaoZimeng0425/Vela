import CommonTools
import Foundation
import ProcessRunner

/// 替模拟桌面跑模型写的命令:`~` 是那张桌面的临时目录,只写得进那里。
/// 真的主目录读不到,不联网,也碰不到别的进程(剪贴板、钥匙串、打开应用都走系统服务,一并封掉)——
/// 这里没有人点审批,命令得在哪儿都闯不了祸
struct BenchScriptRunner: ScriptRunning {
    let home: URL

    func run(command: String, timeout: Duration) async throws -> ScriptResult {
        let temporary = home.appendingPathComponent(".tmp")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        let process = try SystemProcess(
            executable: "/usr/bin/sandbox-exec", arguments: ["-p", try profile(), "/bin/zsh", "-c", command],
            currentDirectory: home, environment: ["HOME": home.path, "TMPDIR": temporary.path], mergeOutput: true)
        let output = try await process.output(within: timeout)
        return ScriptResult(exitCode: output.exitCode, output: output.stdout)
    }

    private func profile() throws -> String {
        let desk = try Self.literal(home), real = try Self.literal(FileManager.default.homeDirectoryForCurrentUser)
        return """
        (version 1)
        (allow default)
        (deny file-write*)
        (deny file-read* (subpath \(real)))
        (allow file-read-metadata)
        (allow file-read* file-write* (subpath \(desk)))
        (allow file-write* (literal "/dev/null") (literal "/dev/zero") (literal "/dev/tty") (subpath "/dev/fd"))
        (deny network*)
        (deny signal (target others))
        (deny mach-lookup)
        (allow mach-lookup (global-name "com.apple.system.opendirectoryd.libinfo") (global-name "com.apple.system.notification_center"))
        """
    }

    /// 沙箱按内核看到的真实路径认(/var 要写成 /private/var)
    private static func literal(_ url: URL) throws -> String {
        guard let resolved = realpath(url.path, nil) else { throw ProcessRunError.launchFailed("找不到 \(url.path)") }
        defer { free(resolved) }
        let path = String(cString: resolved).replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(path)\""
    }
}
