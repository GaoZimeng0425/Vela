import Foundation

/// 跑脚本之前看内容:认路径 → 读 → 按行归类 → 踩中了或没看完才问 git 是不是项目里已有的。读与问 git 由装配处给
public struct ScriptInspector: Sendable {
    /// 一条命令最多归类几个文件、合计多少字节
    static let fileLimit = 8
    static let byteLimit = 65536
    /// 超过个数或字节的只问提交过没有,最多再问几个
    static let checkLimit = 32
    /// 一个通配符最多取几个:两边的名额加一
    public static let matchLimit = fileLimit + checkLimit + 1
    /// 脚本套脚本最多往下认几回:cd 着自己叫自己的,目录会越走越深
    private static let walkLimit = 16

    public let home: String
    private let read: @Sendable ([String], _ limit: Int) async -> ScriptFile?
    private let isCommitted: @Sendable (ScriptFile) async -> Bool
    private let mask: @Sendable (String) async -> String
    private let matching: @Sendable (String) async -> [String]
    private let readTime: Duration
    private let gitTime: Duration
    private let classifyTime: Duration

    /// matching:带通配符的路径对上哪些文件,排好序。
    /// readTime、gitTime、classifyTime 是一条命令里读文件、问 git、归类各自的合计上限
    public init(home: String,
                read: @escaping @Sendable ([String], _ limit: Int) async -> ScriptFile?,
                isCommitted: @escaping @Sendable (ScriptFile) async -> Bool,
                mask: @escaping @Sendable (String) async -> String,
                matching: @escaping @Sendable (String) async -> [String] = { _ in [] },
                readTime: Duration = .seconds(1), gitTime: Duration = .seconds(2), classifyTime: Duration = .seconds(2)) {
        self.home = home
        self.read = read
        self.isCommitted = isCommitted
        self.mask = mask
        self.matching = matching
        self.readTime = readTime
        self.gitTime = gitTime
        self.classifyTime = classifyTime
    }

    private struct Found {
        let path: String
        let finding: ScriptContents.Finding
    }

    /// 一条命令看下来攒着的
    private struct Walk {
        var queue: [ScriptReference]
        var reading: Duration
        var asking: Duration
        var classifying: Duration
        /// 读过的 shell 脚本的正文:换个目录再跑到它,里面的相对路径指的是另一批文件
        var shellSources: [String: String] = [:]
        var walked: Set<[String]> = []
        var seen: Set<String> = []
        var stamps: [String] = []
        var found: [Found] = []
        var unread: [ScriptInspection.Unread] = []
        var bytes = ScriptInspector.byteLimit
        var classified = 0
        var checked = 0

        var countUsedUp: Bool { classified >= ScriptInspector.fileLimit }

        mutating func miss(_ path: String?, _ why: ScriptInspection.Unread.Why) {
            let item = ScriptInspection.Unread(path: path, why: why)
            if !unread.contains(item) { unread.append(item) }
        }
    }

    /// directory:命令从哪个目录跑;打进终端的不知道,给 nil
    public func inspect(_ command: String, from directory: String?) async -> ScriptInspection {
        let directories = directory.map { [$0] } ?? []
        var walk = Walk(queue: ScriptReferences.list(in: command, home: home, directories: directories),
                        reading: readTime, asking: gitTime, classifying: classifyTime)
        while !walk.queue.isEmpty, !Task.isCancelled {
            let reference = walk.queue.removeFirst()
            if reference.isPattern {
                walk.queue.insert(contentsOf: await expanded(reference, &walk), at: 0)
                continue
            }
            let full = walk.countUsedUp || walk.bytes <= 0
            if full, walk.checked >= Self.checkLimit {
                walk.miss(nil, .tooMany)
                break
            }
            // 读盘时限用完了,后面的一个都读不了
            if walk.reading <= .zero {
                walk.miss(reference.candidates.first, .unfinished)
                break
            }
            await visit(reference, full: full, &walk)
        }
        let unread = walk.unread.map { ScriptInspection.Unread(path: $0.path.map(shortened), why: $0.why) }
        let marks = walk.stamps + unread.map { "\($0.why) \($0.path ?? "")" }
        return ScriptInspection(hits: await hits(walk.found), unread: unread,
                                fingerprint: marks.isEmpty ? nil : marks.joined(separator: "\n"))
    }

    /// 读一个、归类一个;`full` = 归类的名额用完了,只问提交过没有
    private func visit(_ reference: ScriptReference, full: Bool, _ walk: inout Walk) async {
        // 不归类的也读开头一段:分得出直接跑的编译产物
        let limit = full ? 8192 : walk.bytes
        guard let answer = await timed(&walk.reading, { await read(reference.candidates, limit) }) else {
            walk.miss(reference.candidates.first, .unfinished)
            return
        }
        guard let file = answer else { return }
        guard walk.seen.insert(file.path).inserted else {
            if let source = walk.shellSources[file.path] { follow(source, file.path, from: reference, &walk) }
            return
        }
        walk.stamps.append("\(file.path)\0\(file.stamp)")
        guard full else { return await classify(file, reference, &walk) }
        walk.checked += 1
        if reference.runner.isEmpty, file.head.prefix(8192).contains(0) { return }
        if await committed(file, &walk) { return }
        walk.countUsedUp ? walk.miss(nil, .tooMany) : walk.miss(file.path, .unfinished)
    }

    private func classify(_ file: ScriptFile, _ reference: ScriptReference, _ walk: inout Walk) async {
        walk.classified += 1
        let head = file.head.prefix(walk.bytes)
        // 带 NUL 的:直接跑的是编译产物;交给解释器跑的照样会跑,看不了就得问
        guard !head.prefix(8192).contains(0), let source = Self.decode(head) else {
            if !reference.runner.isEmpty, await !committed(file, &walk) { walk.miss(file.path, .binary) }
            return
        }
        let whole = walk.bytes == Self.byteLimit
        walk.bytes -= head.count
        let language = ScriptContents.language(runner: reference.runner, path: file.path, text: source)
        let reading = timedSync(&walk) { ScriptContents.read(source, language, expired: $0) }
        var findings = reading.findings
        let clipped = file.size > head.count
        // 踩中了或没看完才问 git;问不出来(超时、没装、出错)按 agent 写的算
        if !findings.isEmpty || reading.incomplete || clipped {
            if await committed(file, &walk) {
                findings = []
            } else if reading.incomplete || clipped {
                walk.miss(file.path, clipped && whole ? .tooLong : .unfinished)
            }
        }
        walk.found += ordered(findings).map { Found(path: file.path, finding: $0) }
        if language == .shell {
            walk.shellSources[file.path] = source
            follow(source, file.path, from: reference, &walk)
        }
    }

    /// 归类与从脚本里认路径,时限是整条命令合计的;运行被停了也就此打住
    private func timedSync<Value>(_ walk: inout Walk, _ work: (_ expired: @escaping @Sendable () -> Bool) -> Value) -> Value {
        let started = ContinuousClock.now
        let deadline = started.advanced(by: walk.classifying)
        let value = work { Task.isCancelled || ContinuousClock.now >= deadline }
        walk.classifying -= started.duration(to: .now)
        return value
    }

    private func committed(_ file: ScriptFile, _ walk: inout Walk) async -> Bool {
        await timed(&walk.asking, { await isCommitted(file) }) == true
    }

    private func follow(_ source: String, _ path: String, from reference: ScriptReference, _ walk: inout Walk) {
        guard walk.walked.count < Self.walkLimit, walk.walked.insert([path] + reference.directories).inserted else { return }
        // 时间已经用完:连切词都不做
        guard walk.classifying > .zero else { return walk.miss(path, .unfinished) }
        var over = false
        let references = timedSync(&walk) { expired in
            ScriptReferences.list(in: source, home: home, directories: reference.directories, script: path) {
                over = over || expired()
                return over
            }
        }
        // 认到一半的不留:两次停在不同的地方,会被当成文件变了
        if over { walk.miss(path, .unfinished) } else { walk.queue += references }
    }

    /// 带通配符的:第一个对上了文件的目录说了算
    private func expanded(_ reference: ScriptReference, _ walk: inout Walk) async -> [ScriptReference] {
        for pattern in reference.candidates {
            guard let paths = await timed(&walk.reading, { await matching(pattern) }) else {
                walk.miss(pattern, .unfinished)
                return []
            }
            if !paths.isEmpty {
                return paths.map { ScriptReference(candidates: [$0], directories: reference.directories, runner: reference.runner, isLiteral: true) }
            }
        }
        return []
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

    private func shortened(_ path: String) -> String {
        path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    private func hits(_ found: [Found]) async -> [ScriptInspection.Hit] {
        let bare = found.map { ScriptInspection.Hit(path: shortened($0.path), line: $0.finding.line, risk: $0.finding.risk, text: "") }
        let rows = Set(ScriptInspection.shownRows(bare))
        var texts: [String: String] = [:]
        for (hit, item) in zip(bare, found) where rows.contains(hit.row) && texts[hit.row] == nil {
            texts[hit.row] = await mask(item.finding.text)
        }
        return bare.map { .init(path: $0.path, line: $0.line, risk: $0.risk, text: texts[$0.row] ?? "") }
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
