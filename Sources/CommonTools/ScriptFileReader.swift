import AgentCore
import CryptoKit
import Foundation
import ProcessRunner

/// 跑脚本前看内容用的读取端(ADR-0025 第 9 节):读盘,问 git 这份内容是不是最近一次提交里的。
/// 读不到就当没有(与不看一样);git 问不出来就当不是项目里已有的
struct ScriptFileReader: Sendable {
    /// 超过它的不算 blob 编号,一律当 agent 写的
    static let hashLimit = 8 * 1024 * 1024
    /// 装好的依赖与构建产物、系统目录下的不看
    private static let installed: Set<String> = ["node_modules", ".venv", "venv", "site-packages", "Pods", ".build", "DerivedData"]
    private static let systemRoots = ["/usr/", "/bin/", "/sbin/", "/System/", "/Library/", "/Applications/", "/opt/homebrew/", "/nix/"]

    /// 只禁起子进程、联网、写盘:仓库配置里写了什么程序都起不来
    static let profile = #"(version 1)(allow default)(deny process-fork)(deny network*)(deny file-write*)"#
        + #"(allow file-write* (literal "/dev/null"))"#

    /// 不继承任何环境变量与用户配置
    private static let environment = [
        "HOME=/var/empty", "PATH=/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null",
        "GIT_OPTIONAL_LOCKS=0", "GIT_NO_LAZY_FETCH=1", "GIT_NO_REPLACE_OBJECTS=1", "GIT_TERMINAL_PROMPT=0",
    ]

    /// git 用真身:`/usr/bin/git` 是个壳,在这份沙箱里起不来,没装工具时还会弹安装框。Homebrew 的 agent 写得进,不用
    static var gitCandidates: [String] {
        let selected = try? FileManager.default.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link")
        return (selected.map { [$0 + "/usr/bin/git"] } ?? []) + [
            "/Library/Developer/CommandLineTools/usr/bin/git", "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
        ]
    }

    /// 沙箱封着写的那几个文件不会是 agent 改的,不看
    private let protected: Set<String>
    private let sandbox: String
    private let git: [String]

    init(home: String, sandbox: String = "/usr/bin/sandbox-exec", git: [String] = ScriptFileReader.gitCandidates) {
        protected = Set(ScriptSandbox.protectedFiles.map { ScriptSandbox.canonicalPath(of: home + "/" + $0) })
        self.sandbox = sandbox
        self.git = git
    }

    /// 依次试,第一个是普通文件的就是它
    func read(_ candidates: [String], limit: Int) -> ScriptFile? {
        for candidate in candidates {
            guard let resolved = realpath(candidate, nil) else { continue }
            defer { free(resolved) }
            let path = String(cString: resolved)
            var info = stat()
            guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
            let components = path.split(separator: "/")
            guard !Self.systemRoots.contains(where: path.hasPrefix), !protected.contains(path),
                  !components.contains(where: { Self.installed.contains(String($0)) }) else { return nil }
            return contents(of: path, limit: limit)
        }
        return nil
    }

    /// 通配符只在文件名那一段;最多给到归类与只问 git 的名额加一,多出来的让上面知道没看完
    func matching(_ pattern: String) -> [String] {
        let url = URL(fileURLWithPath: pattern)
        let directory = url.deletingLastPathComponent().path
        let name = url.lastPathComponent
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        return names.filter { fnmatch(name, $0, FNM_PERIOD) == 0 }.sorted().prefix(ScriptInspector.matchLimit)
            .map { (directory as NSString).appendingPathComponent($0) }
    }

    /// 非阻塞打开、再认一次是普通文件:换成管道也不会卡住
    private func contents(of path: String, limit: Int) -> ScriptFile? {
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              let data = try? handle.read(upToCount: Self.hashLimit + 1), !data.isEmpty else { return nil }
        guard data.count <= Self.hashLimit else {
            // 没有内容编号的靠大小与时间认:修改时间改得回去,ctime 改不回
            let times = [info.st_mtimespec, info.st_ctimespec].map { "\($0.tv_sec).\($0.tv_nsec)" }
            let stamp = "\(info.st_size):" + times.joined(separator: ":")
            return ScriptFile(path: path, head: Data(data.prefix(limit)), blobID: nil, stamp: stamp, size: Int(info.st_size))
        }
        return ScriptFile(path: path, head: Data(data.prefix(limit)), blobID: Self.blobID(data), size: data.count)
    }

    static func blobID(_ data: Data) -> String {
        var hash = Insecure.SHA1()
        hash.update(data: Data("blob \(data.count)\0".utf8))
        hash.update(data: data)
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// 归类看的和这里比的是同一份字节,中间换不了文件
    func isCommitted(_ file: ScriptFile) async -> Bool {
        guard let blobID = file.blobID, FileManager.default.isExecutableFile(atPath: sandbox),
              let git = git.first(where: FileManager.default.isExecutableFile(atPath:)) else { return false }
        let url = URL(fileURLWithPath: file.path)
        let arguments = ["-i"] + Self.environment + [
            sandbox, "-p", Self.profile, git, "-C", url.deletingLastPathComponent().path,
            "rev-parse", "--verify", "--end-of-options", "HEAD:./" + url.lastPathComponent,
        ]
        guard let process = try? SystemProcess(executable: "/usr/bin/env", arguments: arguments),
              let output = try? await process.output(within: .seconds(2)), output.exitCode == 0 else { return false }
        return output.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == blobID
    }
}

public extension ScriptInspector {
    /// 真读盘、真问 git 的那一个(组装根用)
    static func live(home: String = FileManager.default.homeDirectoryForCurrentUser.path,
                     mask: @escaping @Sendable (String) async -> String) -> ScriptInspector {
        let reader = ScriptFileReader(home: home)
        return ScriptInspector(
            home: home, read: { reader.read($0, limit: $1) }, isCommitted: { await reader.isCommitted($0) }, mask: mask,
            matching: { reader.matching($0) })
    }
}
