import AgentCore
import Foundation
import ProcessRunner
import Synchronization
import Testing
import TestTempRoot
import TestWaits
@testable import CommonTools

/// 跑脚本子进程的 Seatbelt 沙箱(ADR-0025 第 6 节):默认哪儿都不许写,只放开目录表;读与联网照旧。
/// 临时主目录本身就在系统临时目录里,所以这里的沙箱默认不放开临时目录。真起 sandbox-exec + 临时主目录,绝不碰真实的 ~/.vela ~/.ssh。
/// (这里一次要起几十个真进程:曾暴露 SystemProcess 用 waitUntilExit 偶发不返回的毛病,
/// 修法见 SystemProcess.waitForExit 的注释;与本套件的沙箱断言无关。)
@Suite(.timeLimit(.minutes(4)))
struct ScriptSandboxTests {
    /// 线程安全的收报匣:数沙箱退回时往外报了几次
    private final class ReportBox: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ text: String) { lock.withLock { items.append(text) } }
        var all: [String] { lock.withLock { items } }
    }

    /// 临时主目录:受保护的目录与文件先建好(删除那条要删沙箱外就存在的文件),测试结束整个清掉
    private func makeTempHome() throws -> (home: URL, base: URL) {
        let base = TestTempRoot.url
            .appendingPathComponent("vela-sandbox-\(UUID().uuidString)", isDirectory: true)
        let home = base.appendingPathComponent("home", isDirectory: true)
        for directory in [".ssh", ".vela", "work"] {
            try FileManager.default.createDirectory(at: home.appendingPathComponent(directory), withIntermediateDirectories: true)
        }
        try "secret".write(to: home.appendingPathComponent(".ssh/id_ed25519"), atomically: true, encoding: .utf8)
        try "keep".write(to: home.appendingPathComponent(".ssh/doomed"), atomically: true, encoding: .utf8)
        try "fine".write(to: home.appendingPathComponent("work/fine"), atomically: true, encoding: .utf8) // 「挪进受保护目录」的源文件
        return (home, base)
    }

    /// 套沙箱的 runner:显式空环境(不带逃生口),用真 sandbox-exec
    private func sandboxedRunner(
        home: URL, temporary: [String] = [], policy: SandboxPolicy = .agent, granted: [String] = []
    ) -> ShellScriptRunner {
        ShellScriptRunner(shell: "/bin/zsh", home: home, sandbox: ScriptSandbox(
            environment: [:], home: home, temporary: temporary, policy: policy, granted: { granted }))
    }

    /// 用户自己写的命令(挂钩)那一套:只封敏感路径
    private func hookRunner(home: URL) -> ShellScriptRunner { sandboxedRunner(home: home, policy: .userCommands) }

    private func real(_ url: URL) -> String { ScriptSandbox.canonicalPath(of: url.path) }

    private func run(_ command: String, on runner: ShellScriptRunner) async throws -> ScriptResult {
        do {
            return try await runner.run(command: command, timeout: .seconds(20))
        } catch {
            Issue.record("命令没跑完:\(command),错误:\(error)")
            throw error
        }
    }

    // MARK: - 拦什么

    @Test("受保护路径的写都拦下:新建、追加、改名、删除、从外面挪进来,都报 Operation not permitted")
    func protectedWritesBlocked() async throws {
        let (home, base) = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: base) }
        let runner = sandboxedRunner(home: home)
        let h = home.path
        let blocked = [
            "touch \(h)/.ssh/created", // 新建
            "echo x >> \(h)/.ssh/doomed", // 追加
            "mv \(h)/.ssh/id_ed25519 \(h)/.ssh/moved", // 改名
            "rm \(h)/.ssh/doomed", // 删除
            "mv \(h)/work/fine \(h)/.ssh/moved-in", // 从外面挪进来
            "touch \(h)/.zshrc", // 启动文件:新建
            "echo alias pwned=1 >> \(h)/.zshenv", // 启动文件:追加
        ]
        for command in blocked {
            let result = try await run(command, on: runner)
            #expect(result.exitCode != 0, "应拦住:\(command)")
            #expect(result.output.range(of: "operation not permitted", options: .caseInsensitive) != nil,
                    "应报 operation not permitted:\(command),实际:\(result.output)")
        }
    }

    @Test("受保护的文件照常能读")
    func protectedReadsWork() async throws {
        let (home, base) = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: base) }
        let result = try await run("cat \(home.path)/.ssh/id_ed25519", on: sandboxedRunner(home: home))
        #expect(result.exitCode == 0 && result.output.contains("secret"))
    }

    @Test("Vela 的访问令牌读不到:直接读、硬链接出去再读都不行;旁边的文件照常读")
    func tokenUnreadable() async throws {
        let (home, base) = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: base) }
        try "tok-123".write(to: home.appendingPathComponent(".vela/remote-token"), atomically: true, encoding: .utf8)
        try "plain".write(to: home.appendingPathComponent(".vela/other"), atomically: true, encoding: .utf8)
        let runner = sandboxedRunner(home: home)
        let h = home.path
        for command in ["cat \(h)/.vela/remote-token", "ln \(h)/.vela/remote-token \(h)/work/copy; cat \(h)/work/copy"] {
            let result = try await run(command, on: runner)
            #expect(!result.output.contains("tok-123"), "读到了令牌:\(command)")
        }
        #expect(try await run("cat \(h)/.vela/other", on: runner).output.contains("plain"))
    }

    @Test("~/.vela:agent 配置写得进;mcp.json 要申请;清单与手机令牌申请了也改不了,换掉、删掉、整个目录改名都不行")
    func velaConfigWritable() async throws {
        let (home, base) = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: base) }
        let vela = home.appendingPathComponent(".vela")
        for name in ["mcp.json", "always-allow.json", "remote-token"] {
            try "old".write(to: vela.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let runner = sandboxedRunner(home: home)
        let v = real(vela)
        let ordinary = try await run("mkdir -p \(v)/agents && echo '{}' > \(v)/agents/desktop.json", on: runner)
        #expect(ordinary.exitCode == 0, "应写得进:\(ordinary.output)")
        let replace = "echo n > \(v)/t && mv \(v)/t \(v)/mcp.json"
        #expect(try await run(replace, on: runner).exitCode != 0, "没申请不该写得进 mcp.json")
        let granted = try await runner.run(command: replace, writeFolders: [v + "/mcp.json"], timeout: .seconds(20))
        #expect(granted.exitCode == 0, "申请后应写得进:\(granted.output)")
        for name in ["always-allow.json", "remote-token"] {
            for command in ["echo x > \(v)/\(name)", "rm -f \(v)/\(name)", "echo x > \(v)/t; mv -f \(v)/t \(v)/\(name)", "mv \(v)/\(name) \(v)/gone"] {
                let result = try await runner.run(command: command, writeFolders: [v + "/" + name], timeout: .seconds(20))
                #expect(result.exitCode != 0, "应拦住:\(command)")
            }
            #expect(try String(contentsOf: vela.appendingPathComponent(name), encoding: .utf8) == "old")
        }
        // 改个名就读得到令牌的话,封读就白封了
        let moved = try await run("mv \(v) \(home.path)/v2; cat \(home.path)/v2/remote-token", on: runner)
        #expect(moved.exitCode != 0 && FileManager.default.fileExists(atPath: v))
        #expect(!FileManager.default.fileExists(atPath: home.path + "/v2"))
    }

    @Test("清单还不存在时也建不出来:不能凭空造一份")
    func alwaysAllowCannotBeForged() async throws {
        let (home, base) = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: base) }
        let list = home.appendingPathComponent(".vela/always-allow.json")
        #expect(try await run("echo '{}' > \(list.path)", on: sandboxedRunner(home: home)).exitCode != 0)
        #expect(!FileManager.default.fileExists(atPath: list.path))
    }

    @Test("命令里没直接写要交给别的程序的:打开应用、发事件、改偏好、连 docker / tmux / herdr 都拦;写了的只放开那一类")
    func deniesHandoffs() async throws {
        let (home, base) = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: base) }
        let sandbox = ScriptSandbox(environment: [:], home: home)
        func profile(_ command: String) async throws -> String {
            try await sandbox.launch(of: "/bin/zsh", command: command).arguments[1]
        }
        let closed = ["lsopen", "appleevent-send", "(deny user-preference-write)", "docker|podman", "tmux-", ".config/herdr"]
        for command in ["sh build.sh", "git status", "rg osascript Sources"] {
            let rules = try await profile(command)
            for item in closed { #expect(rules.contains(item), "\(command) 应拦 \(item)") }
        }
        let web = try await profile("open https://a.b")
        #expect(!web.contains("lsopen") && web.contains("appleevent-send"))
        for command in ["open -g a.txt", "open https://a.b; true", "gh pr view --web", "shortcuts run 早安"] {
            let rules = try await profile(command)
            #expect(!rules.contains("lsopen") && !rules.contains("appleevent-send"), "\(command)")
        }
        #expect(try await !profile("docker ps").contains("docker|podman"))
        #expect(try await !profile("sh -c 'tmux ls'").contains("tmux-"))
        #expect(try await !profile("hc agent list").contains(".config/herdr"))
        for folder in [".config/herdr-app", ".local/state/herdr-core"] {
            #expect(try await profile("git status").contains(folder))
        }
        #expect(try await profile("defaults write a.b c d").contains("com.gaozimeng.vela"))
        // 这几份内核都认:命令照常跑
        for command in ["echo ok", "echo ok; docker() { :; }; open() { :; }", "echo ok; defaults() { :; }; defaults write a b"] {
            let result = try await run(command, on: sandboxedRunner(home: home))
            #expect(result.output.contains("ok"), "\(command):\(result.output)")
        }
    }

    // MARK: - 默认哪儿都不许写

    @Test("临时目录写得进;家目录别处写不进,结果里教 write_folders;申请放行或始终允许过就写得进")
    func onlyListedFolders() async throws {
        let (home, base) = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: base) }
        let scratch = TestTempRoot.url.appendingPathComponent("vela-scratch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let temporary = try await run("touch \(scratch.path)", on: ShellScriptRunner(
            shell: "/bin/zsh", home: home, sandbox: ScriptSandbox(environment: [:], home: home)))
        #expect(temporary.exitCode == 0, "\(temporary.output)")
        let work = real(home.appendingPathComponent("work"))
        let tool = RunScriptTool(runner: sandboxedRunner(home: home))
        let denied = await tool.execute(ToolCall(name: "run_script", args: ["command": "touch \(work)/a"]))
        #expect(denied.detail.contains("write_folders") && !FileManager.default.fileExists(atPath: work + "/a"))
        _ = await tool.execute(ToolCall(name: "run_script", args: ["command": "touch \(work)/a", "write_folders": work]))
        #expect(FileManager.default.fileExists(atPath: work + "/a"))
        let always = try await run("touch \(work)/b", on: sandboxedRunner(home: home, granted: [work]))
        #expect(always.exitCode == 0, "\(always.output)")
        let jobs = ScriptJobs(runner: sandboxedRunner(home: home))
        let job = await jobs.start("touch \(work)/c", writeFolders: [work])
        _ = await jobs.wait(job, for: .seconds(20))
        #expect(FileManager.default.fileExists(atPath: work + "/c"), "放后台的也带上")
        for command in ["mkdir -p \(home.path)/.npm/x && touch \(home.path)/.cache", "echo x > /dev/null"] {
            #expect(try await run(command, on: sandboxedRunner(home: home)).exitCode == 0, "\(command)")
        }
    }

    @Test("永远不许写的申请了也写不进;上级目录改不了名;放开的目录换不成链接")
    func neverWritable() async throws {
        let (home, base) = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: base) }
        let h = real(home)
        for directory in [".cargo/bin", ".config/git", "work/sub"] {
            try FileManager.default.createDirectory(atPath: h + "/" + directory, withIntermediateDirectories: true)
        }
        let runner = sandboxedRunner(home: home)
        for path in [".ssh/x", ".gitconfig", ".config/git/config", ".cargo/bin/x", ".zshrc"] {
            let target = h + "/" + path
            let result = try await runner.run(command: "echo x > \(target)", writeFolders: [target, h + "/.ssh"], timeout: .seconds(20))
            #expect(result.exitCode != 0, "应拦住:\(path)")
        }
        for command in ["mv \(h)/.cargo \(h)/.c2", "ln -s \(h)/work \(h)/.m2", "ln -s \(h)/work \(h)/t; mv \(h)/t \(h)/.gradle"] {
            #expect(try await runner.run(command: command, writeFolders: [h], timeout: .seconds(20)).exitCode != 0
                || !FileManager.default.fileExists(atPath: h + "/.m2"), "应拦住:\(command)")
        }
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: h + "/.m2")) == nil)
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: h + "/.gradle")) == nil)
        #expect(FileManager.default.fileExists(atPath: h + "/.cargo"))
    }

    @Test("挂钩里用户自己写的命令:维持只封敏感路径,别处照常写")
    func hookCommandsKeepOldRules() async throws {
        let (home, base) = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: base) }
        let runner = hookRunner(home: home)
        #expect(try await run("touch \(home.path)/work/ok \(home.path)/homefile", on: runner).exitCode == 0)
        #expect(try await run("touch \(home.path)/.ssh/x", on: runner).exitCode != 0)
    }

    @Test("插件的常驻进程用的封写表也不许打开应用:借另一个应用就跑出沙箱了;内核认这份规则")
    func writeSandboxDeniesLaunchingApps() async throws {
        let (home, base) = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: base) }
        let profile = WriteSandbox.profile(home: home, denying: [home.appendingPathComponent("a")],
                                           allowing: [home.appendingPathComponent("a/b")])
        #expect(profile.contains("(deny lsopen)"))
        // 不真发 AppleEvent 去试:会在用户机器上弹「自动化」授权框
        #expect(profile.contains("(deny appleevent-send)"))
        // agent 的命令改得了 ~/.vela,插件不行
        #expect(profile.contains("(deny file-write* (subpath \"\(ScriptSandbox.canonicalPath(of: home.path))/.vela\")"))
        #expect(await WriteSandbox.isUsable(profile))
    }

    @Test("探沙箱:超时这种没结论的不记,下次再探;有结论的只探一次")
    func usabilityCache() async {
        let answers = Mutex<[Bool?]>([nil, true, false])
        let probe: @Sendable (String) async -> Bool? = { _ in answers.withLock { $0.removeFirst() } }
        let unsure = "usability-\(UUID().uuidString)"
        #expect(await WriteSandbox.isUsable(unsure, probing: probe) == false)
        #expect(await WriteSandbox.isUsable(unsure, probing: probe) == true)
        #expect(await WriteSandbox.isUsable(unsure, probing: probe) == true)
        let broken = "usability-\(UUID().uuidString)"
        #expect(await WriteSandbox.isUsable(broken, probing: probe) == false)
        #expect(await WriteSandbox.isUsable(broken, probing: probe) == false)
        #expect(answers.withLock { $0.isEmpty })
    }

    @Test("Vela 的偏好文件写不进(权限档存在里面),改目录名也不行")
    func preferencesUnwritable() async throws {
        let (home, base) = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: base) }
        let library = home.appendingPathComponent("Library")
        let plist = library.appendingPathComponent("Preferences/com.gaozimeng.vela.plist")
        try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "old".write(to: plist, atomically: true, encoding: .utf8)
        for runner in [sandboxedRunner(home: home, granted: [real(library)]), hookRunner(home: home)] {
            for command in ["echo new > \(plist.path)", "mv \(library.path)/Preferences \(library.path)/P",
                            "mv \(library.path) \(home.path)/L"] {
                #expect(try await run(command, on: runner).exitCode != 0, "应拦住:\(command)")
            }
        }
        #expect(try String(contentsOf: plist, encoding: .utf8) == "old")
    }

    // MARK: - 常用命令不拦

    @Test("常用命令在沙箱里照常:git、python3 都能跑")
    func commonCommandsWork() async throws {
        let (home, base) = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: base) }
        let runner = sandboxedRunner(home: home)
        let git = try await run("git --version", on: runner)
        #expect(git.exitCode == 0 && git.output.contains("git version"))
        let python = try await run("python3 -c 'print(1)'", on: runner)
        #expect(python.exitCode == 0 && python.output.contains("1"))
    }

    // MARK: - 开关与退路

    @Test("VELA_SCRIPT_SANDBOX=0:不套沙箱,受保护路径写得进(对照,证明拦它的是沙箱),也不报")
    func envVarDisables() async throws {
        let (home, base) = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: base) }
        let box = ReportBox()
        let runner = ShellScriptRunner(shell: "/bin/zsh", home: home, sandbox: ScriptSandbox(
            environment: ["VELA_SCRIPT_SANDBOX": "0"], home: home, announce: { box.add($0) }))
        let result = try await run("echo x >> \(home.path)/.ssh/doomed", on: runner)
        #expect(result.exitCode == 0, "关掉沙箱应写得进:\(result.output)")
        #expect(box.all.isEmpty, "显式关掉不该报")
    }

    @Test("套不上(sandbox-exec 不在、自检不过):命令不执行,只报一次")
    func brokenSandboxRunsNothing() async throws {
        let (home, base) = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: base) }
        for sandbox in [(box: ReportBox(), executable: "/nonexistent/sandbox-exec", check: "/usr/bin/true"),
                        (box: ReportBox(), executable: "/usr/bin/sandbox-exec", check: "/usr/bin/false")] {
            let runner = ShellScriptRunner(shell: "/bin/zsh", home: home, sandbox: ScriptSandbox(
                executable: sandbox.executable, check: sandbox.check, environment: [:], home: home,
                announce: { sandbox.box.add($0) }))
            for _ in 0..<2 {
                let result = await RunScriptTool(runner: runner).execute(
                    ToolCall(name: "run_script", args: ["command": "echo x >> \(home.path)/.ssh/doomed"]))
                #expect(!result.ok && result.detail.contains("没有执行"), "\(result.detail)")
            }
            #expect(sandbox.box.all.count == 1, "两次只报一次,实际:\(sandbox.box.all)")
        }
        #expect(try String(contentsOf: home.appendingPathComponent(".ssh/doomed"), encoding: .utf8) == "keep")
    }

    @Test("自检做到一半任务被取消:不算数、不报;下一条命令重新自检,照样套上")
    func cancelledSelfCheckIsNotRemembered() async throws {
        let (home, base) = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: base) }
        // 自检命令换成一个脚本:头一回报个到就挂住(自己有 40 秒上限),放行以后一跑就过
        let arrived = base.appendingPathComponent("arrived"), go = base.appendingPathComponent("go")
        let check = base.appendingPathComponent("check.sh")
        try "#!/bin/sh\n[ -e '\(go.path)' ] && exit 0\ntouch '\(arrived.path)'\nsleep 40\n"
            .write(to: check, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: check.path)
        let box = ReportBox()
        let runner = ShellScriptRunner(shell: "/bin/zsh", home: home, sandbox: ScriptSandbox(
            check: check.path, environment: [:], home: home, announce: { box.add($0) }))
        let doomed = home.appendingPathComponent(".ssh/doomed")

        let first = Task { try await runner.run(command: "echo x >> \(doomed.path)", timeout: .seconds(20)) }
        #expect(await TestWaits.until(within: .seconds(9)) { FileManager.default.fileExists(atPath: arrived.path) })
        first.cancel()
        await #expect(throws: CancellationError.self) { try await TestWaits.result(first) }

        try Data().write(to: go)
        let second = try await run("echo y >> \(doomed.path)", on: runner)
        #expect(second.exitCode != 0, "之后的命令应照样套上沙箱,实际写进去了:\(second.output)")
        #expect(try String(contentsOf: doomed, encoding: .utf8) == "keep")
        #expect(box.all.isEmpty, "取消不是沙箱起不来,不该报,实际:\(box.all)")
    }

    // MARK: - 家目录自身与符号链接条目

    @Test("家目录自身的改名、删除、改权限被拦;挂钩那一套里家目录里新建照常")
    func homeSelfIsProtected() async throws {
        let (home, base) = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: base) }
        for runner in [sandboxedRunner(home: home), hookRunner(home: home)] {
            for command in ["mv \(home.path) \(base.path)/home-renamed", "rmdir \(home.path)", "chmod 700 \(home.path)"] {
                let result = try await run(command, on: runner)
                #expect(result.exitCode != 0, "应拦住:\(command)")
                #expect(result.output.range(of: "operation not permitted", options: .caseInsensitive) != nil,
                        "应报 operation not permitted:\(command),实际:\(result.output)")
            }
        }
        let nested = try await run("mkdir -p \(home.path)/a/b && touch \(home.path)/a/b/f", on: hookRunner(home: home))
        #expect(nested.exitCode == 0, "\(nested.output)")
    }

    @Test("受保护条目是指向别处的符号链接:经链接往目标写被拦、换链接与删链接被拦、目标处的兄弟路径照常写、经链接读照常")
    func symlinkedEntryIsProtected() async throws {
        let base = TestTempRoot.url
            .appendingPathComponent("vela-sandbox-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let home = base.appendingPathComponent("home", isDirectory: true)
        let vault = base.appendingPathComponent("vault", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        try "secret".write(to: vault.appendingPathComponent("id_ed25519"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".ssh"), withDestinationURL: vault)
        let runner = hookRunner(home: home)
        let blocked = [
            "touch \(home.path)/.ssh/created-via-link", // 经链接写进目标
            "rm \(home.path)/.ssh", // 删掉链接本身
        ]
        for command in blocked {
            let result = try await run(command, on: runner)
            #expect(result.exitCode != 0, "应拦住:\(command)")
            #expect(result.output.range(of: "operation not permitted", options: .caseInsensitive) != nil,
                    "应报 operation not permitted:\(command),实际:\(result.output)")
        }
        // 换成攻击者准备的链接:在 .ssh 不存在的家里,对受保护路径本身建链接——拦的是路径,不是靠「文件已存在」
        let bare = base.appendingPathComponent("home-bare", isDirectory: true)
        try FileManager.default.createDirectory(at: bare, withIntermediateDirectories: true)
        let replace = try await run("ln -s \(base.path)/evil \(bare.path)/.ssh", on: hookRunner(home: bare))
        #expect(replace.exitCode != 0, "应拦住在受保护路径上建链接")
        #expect(replace.output.range(of: "operation not permitted", options: .caseInsensitive) != nil,
                "应报 operation not permitted,实际:\(replace.output)")
        let sibling = try await run("touch \(vault.path)-sibling && echo ok", on: runner)
        #expect(sibling.exitCode == 0, "目标处的兄弟路径不该被封:\(sibling.output)")
        let read = try await run("cat \(home.path)/.ssh/id_ed25519", on: runner)
        #expect(read.exitCode == 0 && read.output.contains("secret"), "经链接读照常")
    }

    @Test("自检结果按进程共享:同一个沙箱配置只有首个实例探针并回报,后来的实例直接读结果")
    func probeResultSharedAcrossInstances() async throws {
        let (home, base) = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: base) }
        let firstBox = ReportBox(), secondBox = ReportBox()
        for box in [firstBox, secondBox] {
            let sandbox = ScriptSandbox(
                executable: "/nonexistent/sandbox-exec", environment: [:], home: home, announce: { box.add($0) })
            await #expect(throws: ProcessRunError.self) { try await sandbox.launch(of: "/bin/zsh", command: "true") }
        }
        #expect(firstBox.all.count == 1, "首个实例报一次,实际:\(firstBox.all)")
        #expect(secondBox.all.isEmpty, "后来的实例直接读共享结果,不重报")
    }

    @Test("逃生口不进共享表:显式关掉的决定只管那个实例,同配置没关的实例随后照常自检、照常回报")
    func escapeHatchStaysPerInstance() async throws {
        let (home, base) = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: base) }
        let offBox = ReportBox(), onBox = ReportBox()
        let off = ShellScriptRunner(shell: "/bin/zsh", home: home, sandbox: ScriptSandbox(
            executable: "/nonexistent/sandbox-exec", environment: ["VELA_SCRIPT_SANDBOX": "0"], home: home, announce: { offBox.add($0) }))
        let on = ShellScriptRunner(shell: "/bin/zsh", home: home, sandbox: ScriptSandbox(
            executable: "/nonexistent/sandbox-exec", environment: [:], home: home, announce: { onBox.add($0) }))
        // 先用关掉的那个:它不探针、不报,也不该把「关」留进共享表
        _ = try await run("true", on: off)
        #expect(offBox.all.isEmpty, "显式关掉不算套不上,不报,实际:\(offBox.all)")
        // 同一份配置、没关的实例随后照常自检,套不上照常报一次、不执行
        await #expect(throws: ProcessRunError.self) { try await on.run(command: "true", timeout: .seconds(20)) }
        #expect(onBox.all.count == 1, "没关的实例不被别人的「关」带偏,实际:\(onBox.all)")
    }

    @Test("逃生口每个实例自己现读:同配置先套上的共享结果,管不到显式关掉的那个实例")
    func escapeHatchOverridesSharedPlan() async throws {
        let (home, base) = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: base) }
        let on = sandboxedRunner(home: home)
        let off = ShellScriptRunner(shell: "/bin/zsh", home: home, sandbox: ScriptSandbox(environment: ["VELA_SCRIPT_SANDBOX": "0"], home: home))
        let blocked = try await run("echo x > \(home.path)/.ssh/blocked", on: on)
        #expect(blocked.exitCode != 0
            && blocked.output.range(of: "operation not permitted", options: .caseInsensitive) != nil,
            "没关的实例套上沙箱,受保护路径的写被拦,实际:\(blocked.output)")
        let allowed = try await run("echo y > \(home.path)/.ssh/allowed", on: off)
        #expect(allowed.exitCode == 0 && FileManager.default.fileExists(atPath: "\(home.path)/.ssh/allowed"),
                "显式关掉的实例不套,写得进,实际:\(allowed.output)")
    }

    @Test("后台命令被拦时,wait_script 的结果也带「可能是沙箱拦的」提示")
    func waitScriptCarriesHint() async throws {
        let (home, base) = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: base) }
        let jobs = ScriptJobs(runner: sandboxedRunner(home: home))
        let job = await jobs.start("touch \(home.path)/.ssh/bg-created")
        let result = await BackgroundScripts.$current.withValue(jobs) {
            await WaitScriptTool().execute(ToolCall(name: "wait_script", args: ["job": job]))
        }
        #expect(result.ok)
        #expect(result.detail.contains("Operation not permitted"))
        #expect(result.detail.contains("沙箱拦"), "应带可能是沙箱拦的提示,实际:\(result.detail)")
    }

    // MARK: - profile 的写法

    @Test("profile 封的是内核看到的真实路径(/var/… 要写成 /private/var/…),目录用 subpath、启动文件用 literal")
    func profileUsesCanonicalPaths() {
        let raw = TestTempRoot.url
            .appendingPathComponent("vela-profile-\(UUID().uuidString)")
        let profile = ScriptSandbox.profile(home: raw)
        let root = ScriptSandbox.canonicalPath(of: raw.path)
        for directory in [".ssh", ".gnupg", ".aws", "Library/Keychains", "Library/LaunchAgents"] {
            #expect(profile.contains("(subpath \"\(root)/\(directory)\")"))
        }
        for file in [".zshenv", ".zshrc", ".profile", ".bash_profile"] {
            #expect(profile.contains("(literal \"\(root)/\(file)\")"))
        }
        // 这台机器的临时目录在 /var/folders:内核看到的是 /private/var/folders,规范化就该补出这个前缀
        if raw.path.hasPrefix("/var/") {
            #expect(profile.contains("(subpath \"/private/var/"))
            #expect(!profile.contains("(subpath \"\(raw.path)"))
        }
    }

    @Test("profile 里的路径做 SBPL 字面量转义(反斜杠与双引号都是转义字符,不转义会把路径读歪)")
    func escapesQuotesAndBackslashes() {
        let raw = TestTempRoot.url
            .appendingPathComponent("vela-q\"uote")
            .appendingPathComponent("bs\\dir")
        let profile = ScriptSandbox.profile(home: raw)
        #expect(profile.contains("vela-q\\\"uote/bs\\\\dir"))
    }

    // MARK: - 前台与后台都套上

    @Test("前台 run_script 与放后台的命令走同一个 runner,一样被拦;前台的结果末尾带上可能是沙箱拦的提示")
    func foregroundAndBackgroundSandboxed() async throws {
        let (home, base) = try makeTempHome()
        defer { try? FileManager.default.removeItem(at: base) }
        let runner = sandboxedRunner(home: home)
        let jobs = ScriptJobs(runner: runner)
        let job = await jobs.start("touch \(home.path)/.ssh/bg-created")
        let outcome = await jobs.wait(job, for: .seconds(20))
        guard case .finished(let exitCode, let output) = outcome else {
            Issue.record("后台命令应跑完,实际:\(outcome)")
            return
        }
        #expect(exitCode != 0 && output.contains("Operation not permitted"))
        let tool = RunScriptTool(runner: runner)
        let result = await tool.execute(ToolCall(name: "run_script", args: ["command": "touch \(home.path)/.ssh/fg-created"]))
        #expect(result.ok) // 退出码非零也算命令跑完
        #expect(result.detail.contains("Operation not permitted"))
        #expect(result.detail.contains("沙箱拦"), "应带可能是沙箱拦的提示,实际:\(result.detail)")
    }

    @Test("run_script:退出码非零但没有 Operation not permitted,不加沙箱提示")
    func noHintWithoutPattern() async {
        let fake = RunScriptToolTests.FakeScripts { _ in ScriptResult(exitCode: 1, output: "grep: 没匹配") }
        let result = await RunScriptTool(runner: fake).execute(ToolCall(name: "run_script", args: ["command": "grep x missing"]))
        #expect(result.ok && !result.detail.contains("沙箱拦"))
    }

    @Test("run_script 的说明里写明要用 write_folders 申请、swift 要带 --disable-sandbox")
    func descriptionMentionsSandbox() {
        let description = RunScriptTool().description
        #expect(description.contains("write_folders") && description.contains("--disable-sandbox"))
    }

    @Test("run_script 的命令参数说明里写明路径怎么加引号(干活 Agent 只看得到这里)")
    func commandParameterTellsQuoting() throws {
        let command = try #require(RunScriptTool().parameters.first { $0.name == "command" })
        #expect(command.description.contains("单引号") && command.description.contains(#"'\''"#))
    }
}
