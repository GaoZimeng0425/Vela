import Foundation
import ProcessRunner
import Synchronization

/// 给别的常驻子进程(插件的 `services`,ADR-0045)套的同一张封写表:跑脚本的沙箱封什么这里就封什么,
/// 外加调用方指定的几处,再在里面放行几个目录(后写的规则盖过先写的)。也不许打开应用、不许发 AppleScript 事件:
/// 别的应用不在沙箱里,打开它或指挥已经开着的终端、访达,都能写进封住的地方。
public enum WriteSandbox {
    public static let executable = "/usr/bin/sandbox-exec"

    public static func profile(home: URL, denying: [URL] = [], allowing: [URL] = []) -> String {
        let rules = [("deny", denying), ("allow", allowing)].compactMap { verb, directories -> String? in
            guard !directories.isEmpty else { return nil }
            let paths = directories
                .map { "(subpath \"\(ScriptSandbox.escaped(ScriptSandbox.canonicalPath(of: $0.path)))\")" }
            return "(\(verb) file-write* \(paths.joined(separator: " ")))"
        }
        return ([ScriptSandbox.profile(home: home), "(deny lsopen)", "(deny appleevent-send)"] + rules).joined(separator: "\n")
    }

    private static let probed = Mutex<[String: Bool]>([:])

    /// 这份规则起得来一条命令吗(起不来就只能不套)。同一份规则按进程只探一次;探到一半被取消的不记
    public static func isUsable(_ profile: String) async -> Bool {
        if let known = probed.withLock({ $0[profile] }) { return known }
        let usable = await probe(profile)
        if !Task.isCancelled { probed.withLock { $0[profile] = usable } }
        return usable
    }

    private static func probe(_ profile: String) async -> Bool {
        guard FileManager.default.isExecutableFile(atPath: executable),
              let probe = try? SystemProcess(executable: executable, arguments: ["-p", profile, "/usr/bin/true"],
                                             mergeOutput: true),
              let output = try? await probe.output(within: .seconds(10))
        else { return false }
        return output.exitCode == 0
    }
}
