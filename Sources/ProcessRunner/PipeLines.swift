import Darwin
import Foundation

/// 字节流拼成行。半行最多攒 `byteLimit` 个字节,超出的当场丢:一直不换行的输出不占内存
struct LineBuffer {
    private let characters: Int
    private let byteLimit: Int
    private var line: [UInt8] = []
    private var overflowed = false

    init(characters: Int) {
        self.characters = characters
        // UTF-8 一个标量最多 4 个字节;多留一个标量,好认出「超了」
        byteLimit = (characters + 1) * 4
    }

    var bufferedBytes: Int { line.count }

    /// 吃进一段,返回其中读完整的行(空行不算)。\n 与 \r 都当换行
    mutating func append(_ chunk: some Sequence<UInt8>) -> [String] {
        var lines: [String] = []
        for byte in chunk {
            if byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r") {
                if let text = finish() { lines.append(text) }
            } else if line.count < byteLimit {
                line.append(byte)
            } else {
                overflowed = true
            }
        }
        return lines
    }

    /// 读到头了:没换行的那半行
    mutating func finish() -> String? {
        guard !line.isEmpty else { return nil }
        let text = String(decoding: line, as: UTF8.self)
        let kept = overflowed || text.count > characters ? String(text.prefix(characters)) + "…" : text
        line.removeAll(keepingCapacity: true)
        overflowed = false
        return kept
    }
}

/// 把一个管道读到 EOF 的事件读源骨架:`fcntl` 置 `O_NONBLOCK`,挂在一条自己的串行队列上,有数据系统叫一下、读一段,
/// 读到 EOF(或读不出,进程退出时管道断开是常事)取消源收摊。事件回调只在有数据时占一下线程,不占住。
/// 怎么吃进读到的字节由子类定(2026-12-30 抽出骨架:按行读的 `PipeLines` 与只留尾部的 `PipeTail` 共用)
class PipeReader: @unchecked Sendable {
    static let chunk = 65536

    private let handle: FileHandle
    private let source: DispatchSourceRead
    // 只在自己的队列上读写
    private var bytes = [UInt8](repeating: 0, count: PipeReader.chunk)

    init(handle: FileHandle, queueLabel: String) {
        self.handle = handle
        source = DispatchSource.makeReadSource(fileDescriptor: handle.fileDescriptor,
                                               queue: DispatchQueue(label: queueLabel, qos: .utility))
    }

    /// 开始读。事件回调强引用 reader,取消时系统放掉回调,环就解了
    func start() {
        let flags = fcntl(handle.fileDescriptor, F_GETFL)
        _ = fcntl(handle.fileDescriptor, F_SETFL, flags | O_NONBLOCK)
        source.setEventHandler { self.drain() }
        source.resume()
    }

    /// 一次只读一段:还有的话系统会再叫
    private func drain() {
        let count = bytes.withUnsafeMutableBytes { Darwin.read(handle.fileDescriptor, $0.baseAddress, $0.count) }
        if count > 0 {
            swallow(bytes[..<count])
        } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
            // 读不出和读到头一样收:进程退出时管道断开是常事
            source.cancel()
            finish()
        }
    }

    /// 吃进一段(子类定:按行拼 / 只留尾部)
    func swallow(_ chunk: ArraySlice<UInt8>) {}
    /// 读到头了,这一路收摊:把攒下的交出去(子类定)
    func finish() {}
}

/// 把一个管道按行读到 EOF:一个管道一条队列,互不拖累
final class PipeLines: PipeReader, @unchecked Sendable {
    private let onLine: @Sendable (String) -> Void
    private let onEnd: @Sendable () -> Void
    // 只在自己的队列上读写
    private var buffer: LineBuffer

    private init(handle: FileHandle, characters: Int, onLine: @escaping @Sendable (String) -> Void,
                 onEnd: @escaping @Sendable () -> Void) {
        buffer = LineBuffer(characters: characters)
        self.onLine = onLine
        self.onEnd = onEnd
        super.init(handle: handle, queueLabel: "vela.pipe-lines")
    }

    /// 开始读。`onEnd`:读到头了、最后一行也交出去之后调一次。读的这一头自己活到读完
    static func read(_ handle: FileHandle, characters: Int, onLine: @escaping @Sendable (String) -> Void,
                     onEnd: @escaping @Sendable () -> Void) {
        let reader = PipeLines(handle: handle, characters: characters, onLine: onLine, onEnd: onEnd)
        reader.start()
    }

    override func swallow(_ chunk: ArraySlice<UInt8>) {
        buffer.append(chunk).forEach(onLine)
    }

    override func finish() {
        if let last = buffer.finish() { onLine(last) }
        onEnd()
    }
}

/// 裸字节、只留尾部 `limit` 个字节(回读只用尾部;`yes` 这类刷屏命令不会把内存吃光)。
/// 给 `SystemProcess` 读子进程的 stdout / stderr 用:一个管道一条队列,互不拖累;读到头把尾部交给 `onEnd`
final class PipeTail: PipeReader, @unchecked Sendable {
    private let limit: Int
    private let onEnd: @Sendable (Data) -> Void
    // 只在自己的队列上读写
    private var tail = Data()

    private init(handle: FileHandle, limit: Int, onEnd: @escaping @Sendable (Data) -> Void) {
        self.limit = limit
        self.onEnd = onEnd
        super.init(handle: handle, queueLabel: "vela.pipe-tail")
    }

    /// 开始读。读到头把尾部交给 `onEnd`(只交一次)。读的这一头自己活到读完
    static func read(_ handle: FileHandle, limit: Int, onEnd: @escaping @Sendable (Data) -> Void) {
        let tailer = PipeTail(handle: handle, limit: limit, onEnd: onEnd)
        tailer.start()
    }

    override func swallow(_ chunk: ArraySlice<UInt8>) {
        tail.append(contentsOf: chunk)
        if tail.count > limit { tail.removeFirst(tail.count - limit) }
    }

    override func finish() {
        onEnd(tail)
        tail = Data()
    }
}
