import Foundation

/// 一条命令要跑的脚本文件里踩中的高危(ADR-0025 第 9 节,2026-12-28)
public struct ScriptInspection: Sendable, Equatable {
    public struct Hit: Sendable, Equatable {
        /// 上卡用的路径:解析过软链接,家目录写成 `~`
        public let path: String
        public let line: Int
        public let risk: CommandRisk
        /// 那一行,密钥已换成引用;排在卡上放不下的那些行给空串
        public let text: String

        public init(path: String, line: Int, risk: CommandRisk, text: String) {
            self.path = path
            self.line = line
            self.risk = risk
            self.text = text
        }
    }

    public let hits: [Hit]
    /// 读过的每个文件的路径与内容编号,放行后执行前比一遍;一个都没读到是 nil
    public let fingerprint: String?

    public init(hits: [Hit] = [], fingerprint: String? = nil) {
        self.hits = hits
        self.fingerprint = fingerprint
    }

    public static let none = ScriptInspection()

    /// 卡上最多列几行,只有这几行的原文要过一遍密钥
    static let shownLines = 5
}

/// 读到的一个脚本文件
public struct ScriptFile: Sendable {
    /// 解析过软链接的真实路径
    public let path: String
    /// 开头那一段,归类只看它
    public let head: Data
    /// 整个文件按 git 算的 blob 编号;太大没算的是 nil,一律当 agent 写的
    public let blobID: String?
    /// 内容换没换过看它:有编号的就是编号
    public let stamp: String

    public init(path: String, head: Data, blobID: String?, stamp: String? = nil) {
        self.path = path
        self.head = head
        self.blobID = blobID
        self.stamp = stamp ?? blobID ?? ""
    }
}

/// 跑脚本之前看内容:认路径 → 读 → 按行归类 → 踩中了才问 git 是不是项目里已有的。读与问 git 由装配处给
public struct ScriptInspector: Sendable {
    /// 一条命令最多看几个文件、归类合计多少字节
    static let fileLimit = 8
    static let byteLimit = 65536
    /// 脚本套脚本最多往下认几回:cd 着自己叫自己的,目录会越走越深
    private static let walkLimit = 16

    public let home: String
    private let read: @Sendable ([String], _ limit: Int) async -> ScriptFile?
    private let isCommitted: @Sendable (ScriptFile) async -> Bool
    private let mask: @Sendable (String) async -> String
    private let readTime: Duration
    private let gitTime: Duration

    /// readTime、gitTime 是一条命令里读文件、问 git 各自的合计上限
    public init(home: String,
                read: @escaping @Sendable ([String], _ limit: Int) async -> ScriptFile?,
                isCommitted: @escaping @Sendable (ScriptFile) async -> Bool,
                mask: @escaping @Sendable (String) async -> String,
                readTime: Duration = .seconds(1), gitTime: Duration = .seconds(2)) {
        self.home = home
        self.read = read
        self.isCommitted = isCommitted
        self.mask = mask
        self.readTime = readTime
        self.gitTime = gitTime
    }

    private struct Found {
        let path: String
        let finding: ScriptContents.Finding
    }

    /// directory:命令从哪个目录跑;打进终端的不知道,给 nil
    public func inspect(_ command: String, from directory: String?) async -> ScriptInspection {
        let directories = directory.map { [$0] } ?? []
        var queue = ScriptReferences.list(in: command, home: home, directories: directories)
        // 读过的 shell 脚本的正文:换个目录再跑到它,里面的相对路径指的是另一批文件
        var shellSources: [String: String] = [:]
        var walked: Set<[String]> = []
        var seen: Set<String> = []
        var stamps: [String] = []
        var found: [Found] = []
        var bytes = Self.byteLimit
        var reading = readTime
        var asking = gitTime
        func follow(_ source: String, _ path: String, from reference: ScriptReference) {
            guard walked.count < Self.walkLimit, walked.insert([path] + reference.directories).inserted else { return }
            queue += ScriptReferences.list(in: source, home: home, directories: reference.directories, script: path)
        }
        while !queue.isEmpty, seen.count < Self.fileLimit, bytes > 0, reading > .zero {
            let reference = queue.removeFirst()
            let limit = bytes
            guard let file = await timed(&reading, { await read(reference.candidates, limit) }) ?? nil else { continue }
            guard seen.insert(file.path).inserted else {
                if let source = shellSources[file.path] { follow(source, file.path, from: reference) }
                continue
            }
            let head = file.head.prefix(bytes)
            guard !head.prefix(8192).contains(0), let source = Self.decode(head) else { continue }
            bytes -= head.count
            stamps.append("\(file.path)\0\(file.stamp)")
            let language = ScriptContents.language(runner: reference.runner, path: file.path, text: source)
            var findings = ScriptContents.findings(in: source, language)
            // 踩中了才问 git;问不出来(超时、没装、出错)按 agent 写的算
            if !findings.isEmpty, await timed(&asking, { await isCommitted(file) }) == true { findings = [] }
            found += ordered(findings).map { Found(path: file.path, finding: $0) }
            if language == .shell {
                shellSources[file.path] = source
                follow(source, file.path, from: reference)
            }
        }
        return ScriptInspection(hits: await hits(found), fingerprint: stamps.isEmpty ? nil : stamps.joined(separator: "\n"))
    }

    /// `\r\n` 归一;截断处可能切在一个字中间,退掉那几个字节
    private static func decode(_ head: Data) -> String? {
        var text = head
        while !text.isEmpty, String(data: text, encoding: .utf8) == nil, text.count > head.count - 4 { text = text.dropLast() }
        let source = String(data: text, encoding: .utf8) ?? String(data: head, encoding: .isoLatin1)
        return source?.replacingOccurrences(of: "\r\n", with: "\n")
    }

    /// 按行号、类排好:归类给的是集合,顺序不固定的话同一份文件两次的卡面会对不上
    private func ordered(_ findings: [ScriptContents.Finding]) -> [ScriptContents.Finding] {
        let rank = { (risk: CommandRisk) in CommandRisk.allCases.firstIndex(of: risk) ?? 0 }
        return findings.sorted { ($0.line, rank($0.risk)) < ($1.line, rank($1.risk)) }
    }

    private func hits(_ found: [Found]) async -> [ScriptInspection.Hit] {
        var shown: [String: String] = [:]
        var result: [ScriptInspection.Hit] = []
        for item in found {
            let key = "\(item.path)\0\(item.finding.line)"
            if shown[key] == nil, shown.count < ScriptInspection.shownLines { shown[key] = await mask(item.finding.text) }
            let path = item.path.hasPrefix(home + "/") ? "~" + item.path.dropFirst(home.count) : item.path
            result.append(.init(path: path, line: item.finding.line, risk: item.finding.risk, text: shown[key] ?? ""))
        }
        return result
    }

    /// 在余下的时间里做一件事,超时给 nil、不等它(卡住的读盘叫不停);用掉的从余量里扣
    private func timed<Value: Sendable>(_ left: inout Duration, _ work: @escaping @Sendable () async -> Value) async -> Value? {
        guard left > .zero else { return nil }
        let limit = left
        let started = ContinuousClock.now
        let (stream, continuation) = AsyncStream<Value>.makeStream()
        let worker = Task.detached {
            continuation.yield(await work())
            continuation.finish()
        }
        let timer = Task.detached {
            try? await Task.sleep(for: limit)
            continuation.finish()
        }
        defer {
            worker.cancel()
            timer.cancel()
        }
        var value: Value?
        for await next in stream {
            value = next
            break
        }
        left -= started.duration(to: .now)
        return value
    }
}
