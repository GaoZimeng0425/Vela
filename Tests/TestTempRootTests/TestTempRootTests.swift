import Foundation
import Testing
import TestTempRoot

@Suite("共用的临时目录根", .timeLimit(.minutes(1)))
struct TestTempRootTests {
    @Test("根在这份检出的 .build/tmp 底下,已经建好,同一进程里每次拿到的是同一个")
    func rootExists() {
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: TestTempRoot.url.path, isDirectory: &isDirectory) && isDirectory.boolValue)
        let checkout = URL(fileURLWithPath: #filePath) // Tests/TestTempRootTests/本文件 → 检出的根;feat-test 读:Tests/TestTempRootTests/
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        #expect(TestTempRoot.url.deletingLastPathComponent().path == checkout.path + "/.build/tmp")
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
            // 设置仓由系统的 cfprefsd 代写,进程退出后它也不该把根建回来
            UserDefaults(suiteName: TestTempRoot.suiteName("exit"))?.set(true, forKey: "written")
            FileHandle.standardOutput.write(Data("root=\(TestTempRoot.url.path)\n".utf8))
        }
        let output = String(decoding: try #require(result).standardOutputContent, as: UTF8.self)
        let line = try #require(output.split(separator: "\n").first { $0.hasPrefix("root=") })
        let childRoot = String(line.dropFirst("root=".count))
        #expect(childRoot != TestTempRoot.url.path)
        #expect(!FileManager.default.fileExists(atPath: childRoot))
        #expect(FileManager.default.fileExists(atPath: mine.path))
    }

    @Test("设置仓的文件落在临时目录根里,不进 ~/Library/Preferences")
    func suiteStaysInRoot() throws {
        let name = TestTempRoot.suiteName("probe")
        let defaults = try #require(UserDefaults(suiteName: name))
        defaults.set(true, forKey: "written")
        defaults.synchronize()
        #expect(FileManager.default.fileExists(atPath: name + ".plist"))
        #expect(name.hasPrefix(TestTempRoot.url.path + "/"))
        let preferences = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences")
        let leaked = try FileManager.default.contentsOfDirectory(atPath: preferences.path)
            .filter { $0.contains(URL(fileURLWithPath: name).lastPathComponent) }
        #expect(leaked.isEmpty)
    }

    /// 拿系统临时目录的几种写法,不分大小写(第一个连 `NSTemporaryDirectory()` 一起)。
    /// 不查 `/tmp` 字面量:测试里多是只拿来解析、不写盘的路径
    private static let directUses = ["temporaryDirectory", "itemReplacementDirectory", "TMPDIR", "mktemp", "mkdtemp", "mkstemp"]

    @Test("测试代码不直接用系统的临时目录,一律经 TestTempRoot.url;设置仓的名字一律经 TestTempRoot.suiteName")
    func noDirectSystemTemporaryDirectory() throws {
        let tests = URL(fileURLWithPath: #filePath) // Tests/TestTempRootTests/本文件 → Tests;feat-test 读:Tests/
            .deletingLastPathComponent().deletingLastPathComponent()
        let skipped = ["TestTempRoot/", "TestTempRootTests/"]
        let files = try #require(FileManager.default.enumerator(atPath: tests.path)).compactMap { $0 as? String }
            .filter { path in path.hasSuffix(".swift") && !skipped.contains { path.hasPrefix($0) } }
        #expect(files.count > 100) // 路径算错时别静默放过
        var wrong: [String] = []
        var named: [String] = []
        for file in files.sorted() {
            let text = try String(contentsOf: tests.appendingPathComponent(file), encoding: .utf8)
            let hits = text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
                .filter { line in Self.directUses.contains { line.element.range(of: $0, options: .caseInsensitive) != nil } }
                .map { $0.offset + 1 }
            if !hits.isEmpty { wrong.append("\(file) 第 \(hits.map(String.init).joined(separator: "、")) 行") }
            // 只比处数:每建一份设置仓,同一个文件里就该有一个从 suiteName 要来的名字
            let count = { (needle: String) in text.components(separatedBy: needle).count - 1 }
            if count("UserDefaults(suiteName:") > count("TestTempRoot.suiteName(") { named.append(file) }
        }
        #expect(wrong.isEmpty, "直接用了系统的临时目录,改用 TestTempRoot.url:\(wrong.joined(separator: ";"))")
        #expect(named.isEmpty, "设置仓用了普通名字,会在 ~/Library/Preferences 里留文件,改用 TestTempRoot.suiteName:\(named.joined(separator: "、"))")
    }
}
