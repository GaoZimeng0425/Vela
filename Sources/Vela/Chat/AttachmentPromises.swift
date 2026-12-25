import AppKit

/// 对方答应现写的文件(NSFilePromiseReceiver;测试换成假的)
protocol PromisedFiles {
    /// 调 `write` 之前能知道的个数
    var announcedCount: Int { get }
    /// 调过 `write` 之后能知道的个数(一个接收者可能交好几个)
    var namedCount: Int { get }
    var contentTypes: [String] { get }
    func write(into directory: URL, deliver: @escaping @Sendable (URL, String?) -> Void)
}

extension NSFilePromiseReceiver: PromisedFiles {
    var announcedCount: Int { max(1, fileTypes.count) }
    var namedCount: Int { fileNames.count }
    var contentTypes: [String] { fileTypes }

    func write(into directory: URL, deliver: @escaping @Sendable (URL, String?) -> Void) {
        // 回调在后台队列:必须标 @Sendable,不然它跟着调用方的 MainActor 隔离,一回调就崩
        receivePromisedFiles(atDestination: directory, options: [:], operationQueue: OperationQueue()) { @Sendable url, error in
            deliver(url, error?.localizedDescription)
        }
    }
}

/// 文件承诺(「照片」、邮件这类拖出来的不是现成文件):写进自己的附件目录,一次拖放的到齐了合成一批加
extension ChatInputModel {
    /// 对方多久不交就不等了:等着的时候发送键点不了
    static let promiseTimeout: Duration = .seconds(60)

    func receive(_ receivers: [any PromisedFiles], timeout: Duration = promiseTimeout) {
        // 草稿装不下的不叫对方写
        var room = AttachmentIntake.limit - attachments.count
        var taken: [any PromisedFiles] = []
        var over = 0
        for receiver in receivers {
            if room > 0 { taken.append(receiver) } else { over += receiver.announcedCount }
            room -= receiver.announcedCount
        }
        let batch = PromiseBatch(input: self, expected: taken.map(\.announcedCount), over: over)
        promiseBatches.append(batch)
        pendingIntakes += 1
        batch.startTimer(timeout)
        for (index, receiver) in taken.enumerated() {
            do {
                let directory = try store.makeDirectory()
                batch.willWrite(index, into: directory)
                receiver.write(into: directory) { url, failure in
                    Task { @MainActor in batch.deliver(index, url, failure) }
                }
                batch.expect(index, atLeast: receiver.namedCount)
            } catch {
                batch.deliver(index, nil, error.localizedDescription)
            }
        }
        batch.finishIfComplete()
    }
}

/// 一次拖放里的那些承诺
@MainActor
final class PromiseBatch {
    private enum State { case waiting, finished, dropped }

    private weak var input: ChatInputModel?
    private var state = State.waiting
    private var expected: [Int]
    private var arrived: [Int]
    /// 按拖的次序一个接收者一格
    private var files: [[URL]]
    /// 给每个接收者写东西的目录
    private var directories: [URL?]
    private var failures: [String] = []
    private let over: Int
    private var timer: Task<Void, Never>?

    init(input: ChatInputModel, expected: [Int], over: Int) {
        self.input = input
        self.expected = expected
        self.over = over
        arrived = expected.map { _ in 0 }
        files = expected.map { _ in [] }
        directories = expected.map { _ in nil }
    }

    func willWrite(_ index: Int, into directory: URL) {
        directories[index] = directory
    }

    func startTimer(_ timeout: Duration) {
        timer = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return } // 到齐了,或被放弃了
            self?.finish()
        }
    }

    func expect(_ index: Int, atLeast count: Int) {
        expected[index] = max(expected[index], count)
    }

    func deliver(_ index: Int, _ url: URL?, _ failure: String?) {
        guard let input else { return }
        var (url, failure) = (url, failure)
        // 只认写进给它那个目录的:别处的文件不是这次写的,不改权限、不删、不收
        if let given = url, !(directories[index].map { AttachmentStore.isInside(given, $0) } ?? false) {
            (url, failure) = (nil, "「\(AttachmentIntake.visible(given.lastPathComponent))」交到了别处,没收")
        }
        // 不等了之后到的(超时、点掉了)不要
        if state == .dropped {
            if let url { input.store.discard(url) }
            return
        }
        arrived[index] += 1
        let file = accept(url, failure, store: input.store)
        // 比报的数多交的:那一批已经加了,单独补上
        if state == .finished {
            if let file { input.add([.file(file)], owned: [file]) }
            failures.forEach { input.notice("附件没加上:\($0)") }
            failures = []
            return
        }
        if let file { files[index].append(file) }
        finishIfComplete()
    }

    private func accept(_ url: URL?, _ failure: String?, store: AttachmentStore) -> URL? {
        if let failure {
            failures.append(failure)
        } else if let url {
            do {
                try store.secure(url)
                return url
            } catch {
                failures.append("「\(AttachmentIntake.visible(url.lastPathComponent))」不是普通文件")
            }
        }
        return nil
    }

    func finishIfComplete() {
        if zip(arrived, expected).allSatisfy({ $0 >= $1 }) { finish() }
    }

    /// 到齐或超时:有的按拖的次序一次加进草稿,没加上的合成一句
    private func finish() {
        guard state == .waiting, let input else { return }
        let missing = zip(arrived, expected).reduce(0) { $0 + max(0, $1.1 - $1.0) }
        state = missing > 0 ? .dropped : .finished
        timer?.cancel()
        var problems = failures.first.map { ["\(failures.count) 个附件没加上:\($0)"] } ?? []
        if missing > 0 { problems.append("拖来的文件有 \(missing) 个一直没交过来,不等了。可以先存到访达里再添加") }
        failures = []
        if !problems.isEmpty { input.notice(problems.joined(separator: ";")) }
        let ready = files.flatMap { $0 }
        files = [] // 从这里起归草稿管:之后点掉别的「正在接收」时,`abandon` 不能再删它们
        input.add(ready.map { .file($0) }, owned: ready, alreadyOver: over) // 先排上再减,中间不留能发的空当
        input.pendingIntakes -= 1
    }

    /// 用户点掉了「正在接收」:已经写下的删掉,后到的不收
    func abandon() {
        guard let input, state != .dropped else { return }
        state = .dropped
        timer?.cancel()
        files.joined().forEach(input.store.discard)
        files = []
    }
}
