import Foundation
import Testing
@testable import AgentCore

/// 代码里起的命令、只查语法、认路径的几种写法
@Suite("审批:脚本里起的命令与路径", .timeLimit(.minutes(1)))
struct ScriptSpawnTests {
    private func lines(_ text: String, _ language: ScriptContents.Language) -> Set<Int> {
        Set(ScriptContents.findings(in: text, language).map(\.line))
    }

    @Test("字符串里接着写的命令,有一段认得就归类整条", arguments: [
        #"subprocess.run("cd x && rm -rf y", shell=True)"#, #"subprocess.run("sleep 1; rm -rf y", shell=True)"#,
        #"os.system(f"cd {d} && git push --force")"#, #"os.system("true\nrm -rf y")"#,
    ])
    func chained(source: String) {
        #expect(lines(source, .python) == [1])
    }

    @Test("node 的 execSync 同样")
    func nodeChained() {
        #expect(lines(#"execSync("cd x && rm -rf dist")"#, .node) == [1])
    }

    @Test("跨行:参数一行一个的列表、三引号与反引号;行号指到踩中的那一行")
    func multiline() {
        #expect(lines("subprocess.run([\n    \"git\",\n    \"push\",\n    \"--force\",\n])\n", .python) == [4])
        #expect(lines("args = [\n    \"git\",\n    \"push\",\n    \"--force\",\n]\nsubprocess.run(args)\n", .python) == [4])
        #expect(lines("subprocess.run(\"\"\"\nset -e\nrm -rf build\n\"\"\", shell=True)\n", .python) == [3])
        #expect(lines("execSync(`\n  set -e\n  rm -rf build\n`)\n", .node) == [3])
    }

    @Test("只是一句话的字符串、不起进程的多行正文不算")
    func prose() {
        #expect(lines("import subprocess\nprint(\"不要跑 rm -rf x\")\ndef f():\n    \"\"\"\n    rm -rf build\n    \"\"\"\n", .python).isEmpty)
        #expect(lines("DOC = \"\"\"\nrm -rf build\n\"\"\"\n", .python).isEmpty)
        #expect(lines("subprocess.run(\n    [\"ls\"],\n)\nnames = [\n    \"a\",\n    \"b\",\n]\n", .python).isEmpty)
    }

    @Test("直接引入的删除函数", arguments: [
        "from shutil import rmtree\nrmtree(x)", "import shutil as sh\nsh.rmtree(x)", "from os import remove\nf = 1",
        "from os import path, unlink\nf = 1", "from os import rmdir\nf = 1",
    ])
    func importedDeletes(source: String) {
        #expect(!lines(source, .python).isEmpty)
    }

    @Test("fs/promises 起别名的删除;自己定义同名函数不算")
    func aliasedDeletes() {
        for name in ["rm", "unlink", "rmdir"] { #expect(lines("await fsp.\(name)(p)", .node) == [1]) }
        #expect(lines("def rmtree(p):\n    pass\n", .python).isEmpty)
    }

    @Test("起过进程的文件里,别处写好的多行脚本也看", arguments: [
        ("import subprocess\ncmd = \"\"\"\nrm -rf build\n\"\"\"\nsubprocess.run(cmd, shell=True)\n", 3),
        ("import subprocess\nsh(\"\"\"\nrm -rf build\n\"\"\")\n", 3),
    ])
    func storedScript(source: String, line: Int) {
        #expect(lines(source, .python) == [line])
    }

    @Test("带 e 的连写是内联代码,后面的文件是被处理的", arguments: [
        "perl -0777 -ne 'print' x.pl", "perl -pe 's/a/b/' x.pl", "ruby -ne 'print' x.rb", "perl -i.bak -pe 's/a/b/' x.pl",
    ])
    func inlineCluster(command: String) {
        #expect(references(command).isEmpty)
    }

    @Test("选项自带的值里有 e 不算内联", arguments: ["perl -Ilib/core x.pl", "perl -MData::Dumper x.pl", "ruby -Ivendor x.rb"])
    func clusterValue(command: String) {
        #expect(!references(command).isEmpty)
    }

    @Test("for 的值超过 8 个不丢")
    func longLoop() {
        let names = (1...12).map(String.init).joined(separator: " ")
        #expect(references("for f in \(names); do bash $f.sh; done") == (1...12).map { "/w/\($0).sh" })
    }

    @Test("循环里换目录:每个目录的都是候选,各拆一条")
    func loopedDirectories() {
        let found = references("for d in p1 p2; do cd $d; bash build.sh; cd ..; done")
        #expect(found.contains("/w/p1/build.sh") && found.contains("/w/p2/build.sh"))
    }

    @Test("认路径到点就停:到点判断一条命令问一次")
    func stopsWhenExpired() {
        var asked = 0
        let text = (1...50).map { "bash s\($0).sh" }.joined(separator: "\n")
        _ = ScriptReferences.list(in: text, home: "/h", directories: ["/w"]) {
            asked += 1
            return asked > 3
        }
        #expect(asked == 4)
    }

    @Test("一串相对的 cd 不会越接越长")
    func longRunOfDirectoryChanges() {
        let text = String(repeating: "cd sub\n", count: 400) + "bash x.sh"
        let found = ScriptReferences.list(in: text, home: "/h", directories: ["/w"])
        #expect(found.flatMap(\.candidates).allSatisfy { $0.utf8.count <= Int(PATH_MAX) + 5 })
    }

    @Test("反斜杠空格的路径直接跑")
    func escapedSpace() {
        #expect(references(#"/a/my\ dir/x.sh"#).contains("/a/my dir/x.sh"))
    }

    private func references(_ command: String) -> [String] {
        ScriptReferences.list(in: command, home: "/h", directories: ["/w"]).compactMap(\.candidates.first)
    }

    @Test("只查语法不算跑", arguments: [
        "bash -n a.sh", "bash -xn a.sh", "sh -n a.sh", "node --check a.js", "node -c a.js", "php -l a.php", "ruby -c a.rb", "perl -c a.pl",
    ])
    func syntaxOnly(command: String) {
        #expect(references(command).isEmpty)
    }

    @Test("查完语法接着跑的照样看;-c 之后的 n 不算", arguments: ["bash -n a.sh && bash a.sh", "bash a.sh -n", "set -n; bash a.sh"])
    func checkedThenRun(command: String) {
        #expect(references(command) == ["/w/a.sh"])
    }

    @Test("认路径", arguments: [
        ("cd a && (cd lib && ls) && ./clean.sh", "/w/a/clean.sh"), ("cd a && cd - && ./clean.sh", "/w/clean.sh"),
        ("pushd a && popd && ./clean.sh", "/w/clean.sh"), (#""./my scripts/x.sh""#, "/w/my scripts/x.sh"),
        ("'my scripts/x.sh' arg", "/w/my scripts/x.sh"), ("bash x.sh>log", "/w/x.sh"), ("bash ${D:-sub}/x.sh", "/w/sub/x.sh"),
        ("D=${D:-sub}; bash $D/x.sh", "/w/sub/x.sh"), ("env -C sub bash x.sh", "/w/sub/x.sh"), ("bash scripts/*.sh", "/w/scripts/*.sh"),
        ("poetry run python x.py", "/w/x.py"), ("pipenv run ./x.sh", "/w/x.sh"), ("conda run -n dev python x.py", "/w/x.py"),
    ])
    func paths(command: String, expected: String) {
        // 切条认不出子 shell:眼下的目录排第一,之前的跟在后面当后备,读端取第一个在的
        let found = ScriptReferences.list(in: command, home: "/h", directories: ["/w"])
        #expect(found.contains { $0.candidates.contains(expected) })
    }
}
