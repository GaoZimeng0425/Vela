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

/// 把一个管道按行读到 EOF:有数据时系统叫一下,不占协作线程;一个管道一条队列,互不拖累
final class PipeLines: @unchecked Sendable {
    private static let chunk = 65536

    private let handle: FileHandle
    private let source: any DispatchSourceRead
    private let onLine: @Sendable (String) -> Void
    private let onEnd: @Sendable () -> Void
    // 只在自己的队列上读写
    private var buffer: LineBuffer
    private var bytes = [UInt8](repeating: 0, count: PipeLines.chunk)

    private init(handle: FileHandle, characters: Int, onLine: @escaping @Sendable (String) -> Void,
                 onEnd: @escaping @Sendable () -> Void) {
        self.handle = handle
        buffer = LineBuffer(characters: characters)
        self.onLine = onLine
        self.onEnd = onEnd
        let queue = DispatchQueue(label: "vela.pipe-lines", qos: .utility)
        source = DispatchSource.makeReadSource(fileDescriptor: handle.fileDescriptor, queue: queue)
    }

    /// 开始读。`onEnd`:读到头了、最后一行也交出去之后调一次。读的这一头自己活到读完
    static func read(_ handle: FileHandle, characters: Int, onLine: @escaping @Sendable (String) -> Void,
                     onEnd: @escaping @Sendable () -> Void) {
        let reader = PipeLines(handle: handle, characters: characters, onLine: onLine, onEnd: onEnd)
        let flags = fcntl(handle.fileDescriptor, F_GETFL)
        _ = fcntl(handle.fileDescriptor, F_SETFL, flags | O_NONBLOCK)
        // 事件回调强引用 reader,取消时系统放掉回调,环就解了
        reader.source.setEventHandler { reader.drain() }
        reader.source.resume()
    }

    /// 一次只读一段:还有的话系统会再叫
    private func drain() {
        let count = bytes.withUnsafeMutableBytes { Darwin.read(handle.fileDescriptor, $0.baseAddress, $0.count) }
        if count > 0 {
            buffer.append(bytes[..<count]).forEach(onLine)
        } else if count == 0 || (errno != EAGAIN && errno != EINTR) {
            // 读不出和读到头一样收:进程退出时管道断开是常事
            if let last = buffer.finish() { onLine(last) }
            source.cancel()
            onEnd()
        }
    }
}
