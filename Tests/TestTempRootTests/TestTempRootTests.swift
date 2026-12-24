import Foundation
import Testing
import TestTempRoot

@Suite("共用的临时目录根", .timeLimit(.minutes(1)))
struct TestTempRootTests {
    @Test("根在系统临时目录底下,已经建好,同一进程里每次拿到的是同一个")
    func rootExists() {
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: TestTempRoot.url.path, isDirectory: &isDirectory) && isDirectory.boolValue)
        #expect(TestTempRoot.url.deletingLastPathComponent().path == FileManager.default.temporaryDirectory.path)
        #expect(TestTempRoot.url.lastPathComponent.hasPrefix("vela-tests-\(getpid())-"))
    }

    @Test("进程退出时整个根删掉,里面的东西一起没;别的进程的根不动")
    func removedAtExit() async throws {
        let mine = TestTempRoot.url.appendingPathComponent("keep-\(UUID().uuidString)")
        try Data("x".utf8).write(to: mine)
        // 另起一个测试进程,在它自己的根里建几层东西再正常退出;路径经标准输出交回来
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
            let nested = TestTempRoot.url.appendingPathComponent("a/b", isDirectory: true)
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: nested.appendingPathComponent("file"))
            guard FileManager.default.fileExists(atPath: nested.appendingPathComponent("file").path) else { exit(EXIT_FAILURE) }
            FileHandle.standardOutput.write(Data("root=\(TestTempRoot.url.path)\n".utf8))
        }
        let output = String(decoding: try #require(result).standardOutputContent, as: UTF8.self)
        let line = try #require(output.split(separator: "\n").first { $0.hasPrefix("root=") })
        let childRoot = String(line.dropFirst("root=".count))
        #expect(childRoot != TestTempRoot.url.path)
        #expect(!FileManager.default.fileExists(atPath: childRoot))
        #expect(FileManager.default.fileExists(atPath: mine.path))
    }

    /// 有意不进临时目录根的:相对 `Tests/` 的路径 → 处数。现在只有本机干跑写给人看的两份报告(要在进程退出后还在)
    private static let exempt = ["SessionTests/SessionUpgradeTestsLocalDryRun.swift": 2]

    /// 拿系统临时目录的几种写法,不分大小写(第一个连 `NSTemporaryDirectory()` 一起)。
    /// 不查 `/tmp` 字面量:测试里多是只拿来解析、不写盘的路径
    private static let directUses = ["temporaryDirectory", "itemReplacementDirectory", "TMPDIR", "mktemp", "mkdtemp", "mkstemp"]

    @Test("测试代码不直接用系统的临时目录,一律经 TestTempRoot.url")
    func noDirectSystemTemporaryDirectory() throws {
        let tests = URL(fileURLWithPath: #filePath) // Tests/TestTempRootTests/本文件 → Tests;feat-test 读:Tests/
            .deletingLastPathComponent().deletingLastPathComponent()
        let skipped = ["TestTempRoot/", "TestTempRootTests/"]
        let files = try #require(FileManager.default.enumerator(atPath: tests.path)).compactMap { $0 as? String }
            .filter { path in path.hasSuffix(".swift") && !skipped.contains { path.hasPrefix($0) } }
        #expect(files.count > 100) // 路径算错时别静默放过
        var wrong: [String] = []
        for file in files.sorted() {
            let text = try String(contentsOf: tests.appendingPathComponent(file), encoding: .utf8)
            let hits = text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
                .filter { line in Self.directUses.contains { line.element.range(of: $0, options: .caseInsensitive) != nil } }
                .map { $0.offset + 1 }
            if hits.count != Self.exempt[file, default: 0] { wrong.append("\(file) 第 \(hits.map(String.init).joined(separator: "、")) 行") }
        }
        #expect(wrong.isEmpty, "直接用了系统的临时目录,改用 TestTempRoot.url:\(wrong.joined(separator: ";"))")
    }
}
