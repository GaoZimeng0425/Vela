import Foundation

public struct WhoisError: Error, CustomStringConvertible, Sendable {
    public let message: String
    public var description: String { message }
    public init(message: String) {
        self.message = message
    }
}

/// `tailscale whois <ip>` 的解析与判定(自 herdr 的 Whois.swift 搬来;对齐 bridge/src/ws/whois.ts)。
/// 输出是人读格式,User 段的 Name 行即对端账号。
/// loopback 是本机自己,直接放行;命令失败或超时抛错——由调用方按权限错误拒绝,绝不静默放行。
public struct WhoisVerifier: Sendable {
    /// 缺省 ["tailscale","whois"];测试注入 fake 脚本。
    public let command: [String]
    /// 配了就要求 whois 的登录名与之完全一致(只放行自己 tailnet 账号的设备)。
    public let expectedUser: String?
    /// 给 whois 子进程的超时:超时先杀进程、按失败处理,绝不静默放行。
    /// herdr 没有这一条——子进程挂住会让那次调用永远挂着(Vela 补上,2026-12-20)。
    public let timeout: Duration

    public init(
        command: [String] = ["tailscale", "whois"], expectedUser: String? = nil,
        timeout: Duration = .seconds(5)
    ) {
        self.command = command
        self.expectedUser = expectedUser
        self.timeout = timeout
    }

    public func verify(ip: String) async throws -> Bool {
        if isLoopbackIP(ip) { return true }
        let text = try await runProcess(command + [ip], timeout: timeout)
        guard let user = Self.parseUser(text) else { return false }  // 解析不出用户:当未知对端
        if let expected = expectedUser {
            return user == expected
        }
        return true
    }

    /// 从 whois 人读输出里取 User 段的 Name。
    public static func parseUser(_ text: String) -> String? {
        let regex = try? NSRegularExpression(pattern: #"^User:\s*\n\s+Name:\s+(\S+)"#, options: [.anchorsMatchLines])
        guard
            let regex,
            let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
            let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range])
    }
}

/// 回环(127.0.0.0/8、::1,IPv4-mapped IPv6 按 IPv4 判)
public func isLoopbackIP(_ ip: String) -> Bool {
    NetPolicy.isLoopback(ip)
}

/// `tailscale ip -4` 的结果;同样带超时(挂住的子进程会卡住监听方案的判定)。
public func tailscaleIPv4(binary: String = "tailscale", timeout: Duration = .seconds(5)) async throws -> [String] {
    let text = try await runProcess([binary, "ip", "-4"], timeout: timeout)
    return text.split(whereSeparator: \.isWhitespace).map(String.init)
}

/// 跑一个短命子进程拿 stdout;非零退出或超时抛 ``WhoisError``。
/// terminationHandler 形(herdr 09 票:原「先读完再 waitUntilExit」的退出通知路径在满载并行下
/// 会丢通知,实测 1.5h 挂死);退出回调时进程已退、stdout 写端已关,读到 EOF 立刻返回(子进程不留孙进程时)。
/// Vela 加超时(Vela 无此票,机制同源):起跑后挂一个看门狗,到点先让等结果的一方带着超时错走人
/// (不等子进程退出),再对子进程 `SIGTERM`,一秒后还没退就 `SIGKILL`——子进程无视 SIGTERM 时那次调用也不挂着。
/// 读管道直接用裸 fd——Pipe/FileHandle 不是 Sendable,
/// 进不了 @Sendable 的 terminationHandler。
func runProcess(_ command: [String], timeout: Duration) async throws -> String {
    try await withCheckedThrowingContinuation { continuation in
        let outcome = ProcessOutcome(continuation)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command[0])
        process.arguments = Array(command.dropFirst())
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        let outputFD = pipe.fileHandleForReading.fileDescriptor
        let watchdog = Watchdog()
        process.terminationHandler = { process in
            watchdog.cancel()
            let data = readAll(fd: outputFD)
            if process.terminationStatus == 0 {
                outcome.resume(returning: String(data: data, encoding: .utf8) ?? "")
            } else {
                outcome.resume(throwing: WhoisError(message: "\(command[0]) exit \(process.terminationStatus)"))
            }
        }
        do {
            try process.run()
            watchdog.arm(
                pid: process.processIdentifier, after: timeout,
                onTimeout: { outcome.resume(throwing: WhoisError(message: "\(command[0]) 超时")) })
        } catch {
            outcome.resume(throwing: WhoisError(message: "spawn \(command[0]): \(error)"))
        }
    }
}

/// 从 fd 读到 EOF(进程退出后写端已关;若被看门狗杀死同理)。裸 POSIX read,不带对象。
/// 子进程自己再拉起、并继承了写端的孙进程会让这里一直读到它们也退出为止;等结果的那一方不等这里(看门狗到点先放人)。
private func readAll(fd: Int32) -> Data {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 65_536)
    while true {
        let n = read(fd, &buffer, buffer.count)
        if n <= 0 { break }
        data.append(contentsOf: buffer[0..<n])
    }
    return data
}

/// continuation 的单次放行:进程退出与看门狗到点都会来放,谁先到谁放(绝不双放)。
private final class ProcessOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String, any Error>?
    private var used = false

    init(_ continuation: CheckedContinuation<String, any Error>) {
        self.continuation = continuation
    }

    func resume(returning value: String) {
        take()?.resume(returning: value)
    }

    func resume(throwing error: any Error) {
        take()?.resume(throwing: error)
    }

    private func take() -> CheckedContinuation<String, any Error>? {
        lock.lock()
        defer { lock.unlock() }
        guard !used else { return nil }
        used = true
        defer { continuation = nil }
        return continuation
    }
}

/// 到点收摊的看门狗:到点先调 `onTimeout` 放等结果的一方走,再 `SIGTERM`;过了一小会儿还没退
/// (terminationHandler 没调 `cancel`)就 `SIGKILL`。
/// 进程先退就取消。取消可能抢在 `arm` 前面(子进程刚起就退,退出回调先跑):所以另记一个「已经退了」,
/// 之后再来的 `arm` 不装——装上去没人取消,到点会对一个可能已被别的进程复用的 pid 下手。
private final class Watchdog: @unchecked Sendable {
    /// `SIGTERM` 之后留多久再升级到 `SIGKILL`
    private static let escalationGrace: Duration = .seconds(1)

    private let lock = NSLock()
    private var task: Task<Void, Never>?
    /// 进程已经退了(`cancel` 来过)
    private var finished = false

    func arm(pid: Int32, after timeout: Duration, onTimeout: @escaping @Sendable () -> Void) {
        let new = Task<Void, Never> {
            if (try? await Task.sleep(for: timeout)) == nil { return }  // 睡到一半被取消:进程先退了
            onTimeout()
            kill(pid, SIGTERM)
            if (try? await Task.sleep(for: Self.escalationGrace)) == nil { return }  // 这一会儿退了
            kill(pid, SIGKILL)
        }
        lock.lock()
        if finished {
            new.cancel()  // 退出回调已经先跑过:装上去就没人取消了
        } else {
            task = new
        }
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        finished = true
        let current = task
        task = nil
        lock.unlock()
        current?.cancel()
    }
}
