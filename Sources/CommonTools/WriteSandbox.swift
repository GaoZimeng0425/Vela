import Foundation
import ProcessRunner
import Synchronization

/// 给别的常驻子进程(插件的 `services`,ADR-0045)套的同一张封写表:跑脚本的沙箱封什么这里就封什么,
/// 外加整个 ~/.vela(替用户改配置是 agent 的事,插件不行)与调用方指定的几处,再在里面放行几个目录(后写的规则盖过先写的)。也不许打开应用、不许发 AppleScript 事件:
/// 别的应用不在沙箱里,打开它或指挥已经开着的终端、访达,都能写进封住的地方。
/// 麦克风、摄像头、录屏也拦:子进程沿用 Vela 拿到的授权,系统那一层不会再问。
public enum WriteSandbox {
    public static let executable = "/usr/bin/sandbox-exec"

    public static func profile(home: URL, denying: [URL] = [], allowing: [URL] = []) -> String {
        let denied = [home.appendingPathComponent(".vela")] + denying
        let steps = Set(denied.flatMap { steps(to: $0.path) }).sorted().map { "(literal \"\(ScriptSandbox.escaped($0))\")" }
        let fixed = "(deny file-write* \(steps.joined(separator: " ")))"
        let rules = [("deny", denied), ("allow", allowing)].compactMap { verb, directories -> String? in
            guard !directories.isEmpty else { return nil }
            let paths = directories
                .map { "(subpath \"\(ScriptSandbox.escaped(ScriptSandbox.canonicalPath(of: $0.path)))\")" }
            return "(\(verb) file-write* \(paths.joined(separator: " ")))"
        }
        return ([ScriptSandbox.profile(home: home), "(deny lsopen)", "(deny appleevent-send)"] + capture + [fixed] + rules)
            .joined(separator: "\n")
    }

    /// 走到这里的每一级自身,连同路上经过的链接:规则按路径认,上层改个名、链接换个目标,里面就不归规则管了。
    /// 只封自身的改名、删除、替换,里面照常能写
    private static func steps(to path: String) -> Set<String> {
        var steps: Set<String> = []
        var paths = [path]
        while var current = paths.popLast() {
            while current.hasPrefix("/"), current != "/" {
                let parent = (current as NSString).deletingLastPathComponent
                let folder = ScriptSandbox.canonicalPath(of: parent)
                let step = (folder == "/" ? "" : folder) + "/" + (current as NSString).lastPathComponent
                if steps.insert(step).inserted,
                   let target = try? FileManager.default.destinationOfSymbolicLink(atPath: step) {
                    paths.append(target.hasPrefix("/") ? target : folder + "/" + target)
                }
                current = parent
            }
        }
        return steps
    }

    /// 录屏的两条缺一不可(macOS 27 实测):只拦 windowserver,ScreenCaptureKit 照样截得到;只拦 replayd,
    /// CGWindowListCreateImage 照样截得到。联网、发通知、python3、curl、swiftc 在这几条下照常
    private static let capture = [
        "(deny device-microphone)",
        "(deny device-camera)",
        #"(deny mach-lookup (global-name "com.apple.windowserver.active") (global-name "com.apple.replayd"))"#,
    ]

    private static let probed = Mutex<[String: Bool]>([:])

    /// 这份规则起得来一条命令吗(起不来就只能不套)。有结论的同一份规则按进程只探一次;
    /// 超时、没起成、被取消这类没结论的不记,下次再探
    public static func isUsable(_ profile: String) async -> Bool {
        await isUsable(profile, probing: probe)
    }

    /// `probing` 给 nil = 没结论
    static func isUsable(_ profile: String, probing: @Sendable (String) async -> Bool?) async -> Bool {
        if let known = probed.withLock({ $0[profile] }) { return known }
        guard let usable = await probing(profile) else { return false }
        if !Task.isCancelled { probed.withLock { $0[profile] = usable } }
        return usable
    }

    private static func probe(_ profile: String) async -> Bool? {
        guard FileManager.default.isExecutableFile(atPath: executable) else { return false }
        guard let probe = try? SystemProcess(executable: executable, arguments: ["-p", profile, "/usr/bin/true"],
                                             mergeOutput: true),
            let output = try? await probe.output(within: .seconds(10))
        else { return nil }
        return output.exitCode == 0
    }
}
