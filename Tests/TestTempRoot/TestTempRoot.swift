import Foundation

/// 各测试包共用的临时目录根(2026-12-19 用户定,ADR-0034 第 8 节):测试要在盘上建东西,一律建在 `url` 底下,
/// 不直接用系统的临时目录。进程正常退出时整个根删掉,各条测试不用自己收拾。
///
/// 根在这份代码所在检出的 `.build/tmp/` 里(2026-12-30 用户定:临时文件一律在 worktree 里,拆 worktree 时一起删)。
///
/// 为什么:以前直接落在系统临时目录里、多数不删,一天漏约一万个条目,漏多了拖慢整套测试。
///
/// 只删本进程自己建的这一个根。进程崩了、被强行终止时来不及删,根会留下,拆 worktree 时随 `.build/` 一起没;
/// 下一次跑不替它清——分不清是残留还是另一个正在跑的测试进程的。
///
/// 只在测试里用,不进产品;哪个测试包要用就把自己加进 `dependencies`
public enum TestTempRoot {
    /// 各进程的根所在的目录,进程退出后还在,拆 worktree 才删:要留给人看的东西(手动跑的报告)直接放这里。
    /// 按源码位置算,不看环境变量与当前目录:门禁跑、单跑一条、在 Xcode 里跑,落点都一样
    public static let base = URL(fileURLWithPath: #filePath) // Tests/TestTempRoot/本文件 → 检出的根;feat-test 读:Tests/TestTempRoot/
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(".build/tmp", isDirectory: true)

    /// 本进程的临时目录根:第一次用到时建好,并登记退出时删
    public static let url: URL = {
        let root = base.appendingPathComponent("vela-tests-\(getpid())-\(UUID().uuidString.prefix(8))", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            // 不带中间目录:同名的已经在就报错。建成了才登记删除,所以删的一定是自己建的
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        } catch {
            fatalError("测试的临时目录根建不了(\(root.path)):\(error)")
        }
        atexit { TestTempRoot.removeAtExit() }
        return root
    }()

    /// 一份独立设置仓的名字,给 `UserDefaults(suiteName:)` 用;每次都是新的。
    ///
    /// 交回的是绝对路径,设置文件就落在本进程的根里。普通名字会落进 `~/Library/Preferences`,
    /// 而 `removePersistentDomain` 只清内容不删文件,每次留下一个空 plist(2026-12-30 清点时攒了三千多个)
    public static func suiteName(_ label: String) -> String {
        url.appendingPathComponent("\(label).\(UUID().uuidString)").path
    }

    /// 退出时还可能有后台线程在往里写:删到一半冒出新文件会失败,删成了也可能又被连目录一起建回来。
    /// 所以删完再看一眼,还在就再删,最多三次。仍删不掉就说一声,不挡退出
    private static func removeAtExit() {
        var failure: (any Error)?
        for _ in 0..<3 {
            do { try FileManager.default.removeItem(at: url) } catch { failure = error }
            if !FileManager.default.fileExists(atPath: url.path) { return }
        }
        FileHandle.standardError.write(Data("测试的临时目录根没删干净(\(url.path)):\(failure.map { "\($0)" } ?? "又被建回来了")\n".utf8))
    }
}
