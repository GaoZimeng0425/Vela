import Foundation

/// 各测试包共用的临时目录根(2026-12-19 用户定,ADR-0034 第 8 节):测试要在盘上建东西,一律建在 `url` 底下,
/// 不直接用系统的临时目录。进程正常退出时整个根删掉,各条测试不用自己收拾。
///
/// 为什么:以前直接落在系统临时目录里、多数不删,一天漏约一万个条目,漏多了拖慢整套测试。
///
/// 只删本进程自己建的这一个根。进程崩了、被强行终止时来不及删,根会留下;
/// 下一次也不替它清——分不清是残留还是另一个正在跑的测试进程的。
///
/// 只在测试里用,不进产品;哪个测试包要用就把自己加进 `dependencies`
public enum TestTempRoot {
    /// 本进程的临时目录根:第一次用到时建好,并登记退出时删。
    /// 路径的写法照系统给的(`/var/…`,不解析成 `/private/var/…`),与原先直接用系统临时目录时一样
    public static let url: URL = {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-tests-\(getpid())-\(UUID().uuidString.prefix(8))", isDirectory: true)
        do {
            // 不带中间目录:同名的已经在就报错。建成了才登记删除,所以删的一定是自己建的
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        } catch {
            fatalError("测试的临时目录根建不了(\(root.path)):\(error)")
        }
        atexit { TestTempRoot.removeAtExit() }
        return root
    }()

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
