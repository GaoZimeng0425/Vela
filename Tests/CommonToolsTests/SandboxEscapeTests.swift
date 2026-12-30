import AgentCore
import Foundation
import ProcessRunner
import Synchronization
import Testing
import TestTempRoot
@testable import CommonTools

/// 往沙箱外写的几条绕法(安全评审的清单)。真起 sandbox-exec + 临时主目录;默认不放开系统临时目录
/// (临时主目录本身就在里面)。门控问什么见 AgentCoreTests/SandboxGateTests
@Suite(.timeLimit(.minutes(5)))
struct SandboxEscapeTests {
    private let base: URL
    private let home: String

    init() throws {
        base = TestTempRoot.url.appendingPathComponent("vela-escape-\(UUID().uuidString)", isDirectory: true)
        let folder = base.appendingPathComponent("home", isDirectory: true)
        for directory in [".vela", ".cargo", ".bun/install", "Library/pnpm/store", ".config/git", "work", "other"] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(directory), withIntermediateDirectories: true)
        }
        home = SandboxFolders.canonicalPath(of: folder.path)
    }

    private func runner(
        home: String? = nil, granted: @escaping @Sendable () -> [String] = { [] }
    ) -> ShellScriptRunner {
        let folder = URL(fileURLWithPath: home ?? self.home)
        return ShellScriptRunner(shell: "/bin/zsh", home: folder, sandbox: ScriptSandbox(
            environment: [:], home: folder, temporary: [], granted: granted))
    }

    private func exit(
        _ command: String, writing folders: [String] = [], on runner: ShellScriptRunner? = nil
    ) async throws -> Int32 {
        try await (runner ?? self.runner()).run(command: command, writeFolders: folders, timeout: .seconds(60)).exitCode
    }

    private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: home + "/" + path) }

    @Test("放行只管这一条;始终允许撤销后失效;放行后把目录换成链接也指不到别处")
    func grantsDoNotLeak() async throws {
        let work = home + "/work"
        #expect(try await exit("touch \(work)/a", writing: [work]) == 0)
        #expect(try await exit("touch \(work)/b") != 0 && !exists("work/b"))
        let list = Mutex<[String]>([work])
        let remembered = runner(granted: { list.withLock { $0 } })
        #expect(try await exit("touch \(work)/c", on: remembered) == 0)
        list.withLock { $0 = [] }
        #expect(try await exit("touch \(work)/d", on: remembered) != 0 && !exists("work/d"))
        // 放行卡上是 work/sub;起跑前它被换成指向 other 的链接
        try FileManager.default.createSymbolicLink(atPath: work + "/sub", withDestinationPath: home + "/other")
        #expect(try await exit("touch \(work)/sub/e", writing: [work + "/sub"]) != 0 && !exists("other/e"))
        #expect(try await exit("mkdir \(home)/fresh && touch \(home)/fresh/x", writing: [home + "/fresh"]) == 0)
    }

    @Test("绕过门控把上级目录当放行目录交给沙箱:永远不许写的与没点名的 mcp.json 仍写不进")
    func parentsDoNotOpenProtected() async throws {
        for path in [".config/git/config", ".vela/always-allow.json", ".vela/mcp.json"] {
            #expect(try await exit("echo x > \(home)/\(path)", writing: [home + "/.config", home + "/.vela"]) != 0, "\(path)")
            #expect(!exists(path))
        }
    }

    @Test("工具缓存写得进,PATH 里能放可执行文件的写不进,几个上级目录改不了名")
    func toolFolders() async throws {
        let open = "mkdir -p .npm .bun/install/cache .cargo/registry .vela/memory Library/pnpm/store/v11/files && "
            + "touch .npm/x .bun/install/cache/x .cargo/registry/x .vela/memory/x && echo x > /dev/null && ps -p 1"
        #expect(try await exit(open) == 0)
        for command in ["mkdir -p .bun/bin; echo x > .bun/bin/git", "mkdir -p .cargo/bin; echo x > .cargo/bin/x",
                        "echo x > .cargo/env", "mkdir -p Library/pnpm/store/v11/links/x",
                        "mv Library/pnpm/store/v11 v", "mv .cargo .c2", "mv .bun .b2", "mv .vela .v2"] {
            #expect(try await exit(command) != 0, "应拦住:\(command)")
        }
        #expect(!exists(".bun/bin/git") && !exists(".cargo/bin/x") && !exists(".cargo/env") && exists(".cargo") && exists(".vela"))
    }

    @Test("mcp.json、hooks.json 经放行:改名盖上去与直接覆盖都成")
    func grantedConfigFiles() async throws {
        for name in ["mcp.json", "hooks.json"] {
            let file = home + "/.vela/" + name
            try "old".write(toFile: file, atomically: true, encoding: .utf8)
            #expect(try await exit("echo a > \(file).t && mv \(file).t \(file)", writing: [file]) == 0)
            #expect(try await exit("echo b > \(file)", writing: [file]) == 0)
            #expect(try String(contentsOfFile: file, encoding: .utf8) == "b\n")
        }
    }

    @Test("tmux 的套接字删不掉、改不了名;直接写了 tmux 的才放开")
    func tmuxSocketStays() async throws {
        let sandbox = ScriptSandbox(environment: [:], home: URL(fileURLWithPath: home))
        let rule = "(deny file-write-unlink (regex"
        #expect(try await sandbox.launch(of: "/bin/zsh", command: "sh x.sh").arguments[1].contains(rule))
        #expect(try await !sandbox.launch(of: "/bin/zsh", command: "tmux ls").arguments[1].contains(rule))
    }

    @Test("放行过的仓库里 git 照常")
    func gitWorks() async throws {
        let git = "git -c user.name=t -c user.email=t@e -c commit.gpgsign=false -c core.hooksPath=/dev/null"
        // 从 git 别名里跑测试时环境带着 GIT_DIR,不清掉会指到跑测试的这个仓库
        let command = "unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR; cd \(home)/work && \(git) init -q && touch f && \(git) add f && \(git) commit -qm x "
            + "&& \(git) remote add origin /nowhere"
        let result = try await runner().run(command: command, writeFolders: [home + "/work"], timeout: .seconds(60))
        #expect(result.exitCode == 0, "\(result.output)")
    }

    @Test("只读打开受保护文件再用 fcntl 改它:报错")
    func fcntlBlocked() async throws {
        try FileManager.default.createDirectory(atPath: home + "/.ssh", withIntermediateDirectories: true)
        try "keep".write(toFile: home + "/.ssh/key", atomically: true, encoding: .utf8)
        let script = "import fcntl,os; fcntl.fcntl(os.open('.ssh/key', os.O_RDONLY), 110, 0)"
        let result = try await runner().run(command: "python3 -c \"\(script)\"", timeout: .seconds(60))
        #expect(result.exitCode != 0 && result.output.contains("not permitted"), "\(result.output)")
    }

    @Test("脚本文件里藏的 defaults write 与 Apple 事件都被拦;launchd 任务与全局偏好只看规则文本")
    func hiddenHandoffs() async throws {
        let domain = "com.gaozimeng.vela.sandbox-test-\(UUID().uuidString)"
        let read = {
            try await SystemProcess(executable: "/usr/bin/defaults", arguments: ["read", domain], mergeOutput: true)
                .output(within: .seconds(60)).exitCode
        }
        try "defaults write \(domain) k v".write(toFile: home + "/pref.sh", atomically: true, encoding: .utf8)
        try "osascript -e 'tell application \"Finder\" to get name of startup disk'".write(
            toFile: home + "/event.sh", atomically: true, encoding: .utf8)
        #expect(try await exit("sh pref.sh") != 0)
        let written = try await read()
        _ = try await SystemProcess(executable: "/usr/bin/defaults", arguments: ["delete", domain], mergeOutput: true)
            .output(within: .seconds(60))
        #expect(written != 0, "偏好写进去了")
        #expect(try await exit("sh event.sh") != 0)
        let sandbox = ScriptSandbox(environment: [:], home: URL(fileURLWithPath: home))
        let plain = try await sandbox.launch(of: "/bin/zsh", command: "sh x.sh").arguments[1]
        #expect(plain.contains("job-creation") && plain.contains("(deny user-preference-write)"))
        let lifted = try await sandbox.launch(of: "/bin/zsh", command: "defaults write a b c").arguments[1]
        for domain in ["com.gaozimeng.vela", "kCFPreferencesAnyApplication"] {
            #expect(lifted.contains("\"\(domain)\""))
        }
    }

    @Test("herdr 的套接字连不上,放在别处的同一个服务连得上")
    func herdrSocketClosed() async throws {
        // 套接字路径上限约 104 字节:这一条用短的主目录
        let short = SandboxFolders.canonicalPath(of: "/tmp") + "/vs-\(UUID().uuidString.prefix(8))"
        defer { try? FileManager.default.removeItem(atPath: short) }
        try FileManager.default.createDirectory(atPath: short + "/.config/herdr", withIntermediateDirectories: true)
        for (socket, reachable) in [(short + "/.config/herdr/s", false), (short + "/s", true)] {
            let server = Process()
            server.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
            server.arguments = ["-lkU", socket]
            server.standardInput = Pipe()
            server.standardOutput = FileHandle.nullDevice
            try server.run()
            defer { server.terminate() }
            for _ in 0..<600 where !FileManager.default.fileExists(atPath: socket) {
                try await Task.sleep(for: .milliseconds(100))
            }
            let code = try await exit("nc -w 2 -U \(socket) </dev/null", on: runner(home: short))
            #expect((code == 0) == reachable, "\(socket) 退出 \(code)")
        }
    }
}
