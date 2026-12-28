import Testing
@testable import AgentCore

/// 脚本文件内容的归类与认路径(纯函数部分)
@Suite("审批:脚本内容归类", .timeLimit(.minutes(1)))
struct ScriptContentsTests {
    private func lines(_ text: String, _ language: ScriptContents.Language = .shell) -> [Int] {
        ScriptContents.findings(in: text, language).map(\.line).sorted()
    }

    @Test("shell:取踩中的那一行;注释、只打印的 heredoc 不算")
    func shell() {
        #expect(lines("echo a\nrm -rf x\n") == [2])
        #expect(lines("find . \\\n  -name x \\\n  -delete\n") == [1])
        #expect(lines("# rm -rf x\ncat <<EOF\nrm -rf x\nEOF\n").isEmpty)
        #expect(lines("echo it's fine\nls\nrm b.txt\n") == [3])
    }

    @Test("代码:只认删除、起子进程写着的命令、凭据、eval")
    func code() {
        #expect(lines("x = 1\nshutil.rmtree(p)\n", .python) == [2])
        #expect(lines("import subprocess\nsubprocess.run([\"git\", \"push\", \"--force\"])\n", .python) == [2])
        #expect(lines("s = s.replace(\"remove(\", \"drop(\")\nprint(\"rm -rf 不会跑\")\n", .python).isEmpty)
        #expect(lines("// rmSync(x)\n", .node).isEmpty)
    }

    @Test("认路径:解释器跳过选项,内联代码不算跑文件,盖写过的不读盘", arguments: [
        ("python3 -u a.py b.py", ["/w/a.py"]), ("bash -c 'echo hi' x.sh", []), ("echo hi > a.sh && bash a.sh", []),
        ("echo hi >> a.sh && bash a.sh", ["/w/a.sh"]), ("cd sub && ./a.sh", ["/w/sub/a.sh"]), ("swift build", []),
        ("cd \"$X\" && ./a.sh", []), ("node --require ./r.js a.js", ["/w/r.js", "/w/a.js"]),
    ])
    func references(command: String, paths: [String]) {
        let found = ScriptReferences.list(in: command, home: "/h", directories: ["/w"])
        #expect(found.compactMap(\.candidates.first) == paths)
    }

    @Test("$PWD 与 $(pwd):知道在哪个目录才换,跟着 cd 走", arguments: [
        (#"bash "$PWD/a.sh""#, ["/w/a.sh"]), ("cd sub && bash ${PWD}/a.sh", ["/w/sub/a.sh"]), ("bash $(pwd)/a.sh", ["/w/a.sh"]),
    ])
    func workingDirectory(command: String, paths: [String]) {
        let known = ScriptReferences.list(in: command, home: "/h", directories: ["/w"])
        #expect(known.compactMap(\.candidates.first) == paths)
        #expect(ScriptReferences.list(in: command, home: "/h", directories: []).isEmpty)
    }

    @Test("语言:谁来跑优先,其次 #!,再次扩展名")
    func language() {
        #expect(ScriptContents.language(runner: "python3", path: "/a.sh", text: "") == .python)
        #expect(ScriptContents.language(runner: "", path: "/a", text: "#!/usr/bin/env node\n") == .node)
        #expect(ScriptContents.language(runner: "", path: "/a.py", text: "") == .python)
        #expect(ScriptContents.language(runner: "", path: "/a", text: "") == .shell)
    }
}
