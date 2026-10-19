import ApplicationServices
import CoreGraphics
import Foundation

/// HotkeyCenter 真实现的失败方式。**不静默**(spec §4.2):权限缺失/tap 装不上都
/// 通过 Error 抛给组装层,`description` 自带修复指引。
public enum HotkeyError: Error, Sendable, CustomStringConvertible {
    /// AXIsProcessTrusted() == false:没有辅助功能权限,事件流起不来。
    case accessibilityNotTrusted
    /// CGEvent.tapCreate 返回 nil(权限被中途吊销、系统拒绝装 tap 等)。
    case tapCreationFailed

    public var description: String {
        switch self {
        case .accessibilityNotTrusted:
            return """
            Vela 需要辅助功能权限才能监听全局热键。\
            请打开 系统设置 → 隐私与安全性 → 辅助功能,\
            勾选 Vela 后重新启动。\
            (fn 键若被系统占用为输入法切换,还需在 系统设置 → 键盘 → \
            「按下🌐键时」选「无操作」,见 ADR-0006。)
            """
        case .tapCreationFailed:
            return "CGEventTap 创建失败(辅助功能权限可能被吊销,或系统拒绝装 tap)。"
        }
    }
}

// MARK: - 回调收发箱

/// VELA_DEBUG_EVENTS=1 时打印每个原始事件与判定结果(真机诊断用)。
private let hotkeyDebugEvents = ProcessInfo.processInfo.environment["VELA_DEBUG_EVENTS"] == "1"

/// CGEventTap 回调线程的落点。所有可变状态在 lock 下访问(@unchecked Sendable 的全部理由)。
/// CGEvent 只在回调期间有效:这里同步提取字段翻译成 `RawKeyEvent`,绝不把 CGEvent 带出回调。
final class TapInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var engine: HotkeyEngine
    /// 已安排的确认截止(避免同一截止重复排定时器)
    private var scheduledDeadlineMs: UInt64?
    private let continuation: AsyncStream<HotkeyEvent>.Continuation
    /// tap 被系统禁用(超时/Secure Input)时的急救钩子:立即 CGEventTapEnable。
    private let onTapDisabled: @Sendable () -> Void

    init(
        engine: HotkeyEngine,
        continuation: AsyncStream<HotkeyEvent>.Continuation,
        onTapDisabled: @escaping @Sendable () -> Void
    ) {
        self.engine = engine
        self.continuation = continuation
        self.onTapDisabled = onTapDisabled
    }

    /// CGEventTapCallBack 内同步调用(回调线程)。
    func handle(_ event: CGEvent) {
        guard let raw = Self.translate(event) else { return }
        if hotkeyDebugEvents {
            // skew = tick 时钟与事件时间戳之差;确认式按下假定二者同钟(实测 <1ms),真机验收据此复核
            let skewMs = Int64(bitPattern: Self.nowMs()) - Int64(bitPattern: raw.timestampMs)
            FileHandle.standardError.write("[vela-debug] raw=\(raw) skewMs=\(skewMs)\n".data(using: .utf8)!)
        }
        process(raw)
    }

    /// 喂引擎 → 发事件 → 有待定按下就安排截止 tick。tap 回调线程与 tick 定时线程都会调。
    /// 发事件放在锁内:两条线程并发时,先喂的先发(否则可能 Up 跑到 Down 前面)。
    private func process(_ raw: RawKeyEvent) {
        lock.lock()
        let events = engine.feed(raw)
        for event in events {
            if hotkeyDebugEvents {
                FileHandle.standardError.write("[vela-debug] hotkey=\(event)\n".data(using: .utf8)!)
            }
            continuation.yield(event)
        }
        // 新截止要排;tick 处理完截止仍在(早到被忽略)也要重排,否则要等到松键才确认
        let deadline = engine.nextDeadlineMs
        let needsTick = deadline != nil && (deadline != scheduledDeadlineMs || raw.channel == .tick)
        scheduledDeadlineMs = deadline
        lock.unlock()
        if needsTick, let deadline { scheduleTick(at: deadline) }
    }

    /// 截止时刻喂一个时钟 tick(确认式按下,工单 08)。早到的 tick 引擎会忽略并在 `process` 里重排;
    /// 迟到的由下一个键盘事件兜底(引擎按事件时间戳补确认)。
    private func scheduleTick(at deadlineMs: UInt64) {
        let now = Self.nowMs()
        let delayMs = deadlineMs > now ? Int(deadlineMs - now) : 0
        // +1ms 余量:让 tick 落在截止之后而不是恰好之前(早到要多排一轮)
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + .milliseconds(delayMs + 1)) { [weak self] in
            self?.process(.tick(at: Self.nowMs()))
        }
    }

    /// 与 CGEvent.timestamp 同一时钟:CLOCK_UPTIME_RAW(实测偏差 <1ms),毫秒。
    static func nowMs() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1_000_000
    }

    func tapWasDisabled() { onTapDisabled() }

    /// CGEvent → RawKeyEvent。包成静态函数,字段提取集中一处。
    static func translate(_ event: CGEvent) -> RawKeyEvent? {
        let keyCode = UInt32(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        let flags = RawEventFlags(rawValue: UInt32(truncatingIfNeeded: event.flags.rawValue))
        let senderPID = Int32(truncatingIfNeeded: event.getIntegerValueField(.eventSourceUnixProcessID))
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let timestampMs = UInt64(clamping: event.timestamp / 1_000_000)

        switch event.type {
        case .keyDown, .keyUp:
            return RawKeyEvent(
                channel: event.type == .keyDown ? .keyDown : .keyUp,
                keyCode: keyCode,
                pressed: event.type == .keyDown,
                flags: flags,
                isRepeat: isRepeat,
                timestampMs: timestampMs,
                senderPID: senderPID
            )
        case .flagsChanged:
            return RawKeyEvent(
                channel: .flagsChanged,
                keyCode: keyCode,
                pressed: modifierIsPressed(keyCode: keyCode, flags: flags),
                flags: flags,
                isRepeat: isRepeat,
                timestampMs: timestampMs,
                senderPID: senderPID
            )
        default:
            return nil // tap 生命周期事件(tapDisabledByTimeout 等)不经翻译路径
        }
    }

    /// flagsChanged 事件里该 keycode 对应的修饰位现在是按下还是松开。
    private static func modifierIsPressed(keyCode: UInt32, flags: RawEventFlags) -> Bool {
        switch keyCode {
        case HotkeyCodes.fnFlags: return flags.contains(.secondaryFn)
        case 58, 61: return flags.contains(.alternate) // 左/右 option
        case 59, 62: return flags.contains(.control)   // 左/右 control
        case 56, 60: return flags.contains(.shift)     // 左/右 shift
        case 54, 55: return flags.contains(.command)   // 右/左 command
        default: return true // 未知修饰键:按「已按下」处理,交由去重窗口兜底
        }
    }
}

// MARK: - CGEventTap 回调(C 函数指针,不捕获上下文 → 状态全部走 userInfo)

private let hotkeyTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let inbox = Unmanaged<TapInbox>.fromOpaque(userInfo).takeUnretainedValue()
    switch type {
    case .tapDisabledByTimeout, .tapDisabledByUserInput:
        inbox.tapWasDisabled()
    default:
        inbox.handle(event)
    }
    return Unmanaged.passUnretained(event)
}

// MARK: - 真实现 source

/// HotkeySourcing 的 CGEventTap 实现:三注册(fn 双路 / ⌃⌥ / ⌘⌥Space,ADR-0006)。
/// 分层:本类只做「收(CGEvent→RawKeyEvent)→ HotkeyEngine(纯逻辑)→ 发(AsyncStream)」,
/// 判定全部在 engine(可注入合成序列单测);本类不做单测——单测进程装不上 tap。
public final class EventTapHotkeySource: HotkeySourcing, @unchecked Sendable {
    public let events: AsyncStream<HotkeyEvent>

    private let continuation: AsyncStream<HotkeyEvent>.Continuation
    private var inbox: TapInbox!
    private var watchdog: TapWatchdog!
    private let lock = NSLock()
    private var machPort: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapRunLoop: CFRunLoop?
    private var watchdogTimer: Timer?
    private var stopped = false
    private var _lastError: HotkeyError?

    /// `isTrusted` 仅测试注入用(默认 AXIsProcessTrusted)。
    /// - Throws: `HotkeyError.accessibilityNotTrusted`(无权限,description 带指引)/
    ///   `HotkeyError.tapCreationFailed`(初次装 tap 失败)。都不静默。
    /// - Parameter config: 引擎配置(确认式按下阈值等;组装层注入)。
    public init(
        config: HotkeyEngine.Config = HotkeyEngine.Config(),
        isTrusted: @escaping @Sendable () -> Bool = { AXIsProcessTrusted() }
    ) throws {
        // 权限检查前置:无辅助功能权限直接抛错(spec §4.2)。
        guard isTrusted() else { throw HotkeyError.accessibilityNotTrusted }

        let (stream, continuation) = AsyncStream.makeStream(of: HotkeyEvent.self)
        self.events = stream
        self.continuation = continuation

        // 至此 let 成员与带默认值的 var 均已初始化,可以安全捕获 self。

        let inbox = TapInbox(
            engine: HotkeyEngine(config: config, ownPID: getpid()), // 防自环:engine 过滤本 pid 事件
            continuation: continuation,
            onTapDisabled: { [weak self] in _ = self?.emergencyReenable() }
        )
        self.inbox = inbox

        self.watchdog = TapWatchdog(hooks: .init(
            isTapValid: { [weak self] in
                guard let self else { return true } // 已释放:不再触发任何动作
                return self.lock.withLock {
                    self.stopped ? true : (self.machPort.map { CFMachPortIsValid($0) } ?? false)
                }
            },
            isTapEnabled: { [weak self] in
                guard let self else { return true }
                return self.lock.withLock {
                    self.stopped ? true : (self.machPort.map { CGEvent.tapIsEnabled(tap: $0) } ?? false)
                }
            },
            enableTap: { [weak self] in self?.emergencyReenable() ?? false },
            reinstallTap: { [weak self] in self?.reinstallTapOnTapThread() }
        ))

        // 初次装 tap(同步,失败即抛,不静默);挂到后台线程 runloop 跑。
        if hotkeyDebugEvents {
            FileHandle.standardError.write(
                "[vela-debug] init trusted=\(isTrusted())\n".data(using: .utf8)!)
        }
        guard let (port, source) = Self.createTap(inbox: inbox) else {
            if hotkeyDebugEvents {
                FileHandle.standardError.write(
                    "[vela-debug] tapCreate 返回 nil\n".data(using: .utf8)!)
            }
            throw HotkeyError.tapCreationFailed
        }
        if hotkeyDebugEvents {
            FileHandle.standardError.write(
                "[vela-debug] tapCreate 成功 port=\(port)\n".data(using: .utf8)!)
        }
        self.machPort = port
        self.runLoopSource = source

        let thread = Thread { [weak self] in self?.runTapRunLoop() }
        thread.name = "Vela.HotkeyCenter.tap"
        thread.start()
    }

    deinit {
        if let port = machPort { CFMachPortInvalidate(port) }
    }

    /// 停止监听并回收 tap(幂等)。事件流 finish。
    public func stop() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        stopped = true
        let port = machPort
        let source = runLoopSource
        let runLoop = tapRunLoop
        let timer = watchdogTimer
        machPort = nil
        runLoopSource = nil
        watchdogTimer = nil
        lock.unlock()

        timer?.invalidate()
        if let source, let runLoop {
            CFRunLoopRemoveSource(runLoop, source, .commonModes)
        }
        if let port { CFMachPortInvalidate(port) }
        if let runLoop { CFRunLoopStop(runLoop) }
        continuation.finish()
    }

    /// watchdog 重装计数(spec 验收:人为失效信号注入后 +1)。
    public var reinstallCount: Int { watchdog.reinstallCount }

    /// 装载后最近一次错误(watchdog 重建失败会记录并结束流;不静默)。
    public var lastError: HotkeyError? {
        lock.withLock { _lastError }
    }

    // MARK: tap 线程

    private func runTapRunLoop() {
        let cfRunLoop = RunLoop.current.getCFRunLoop()
        if hotkeyDebugEvents {
            FileHandle.standardError.write(
                "[vela-debug] tap runloop 开始运行 source=\(runLoopSource != nil)\n".data(using: .utf8)!)
        }
        lock.withLock { tapRunLoop = cfRunLoop }
        if let source = lock.withLock({ runLoopSource }) {
            CFRunLoopAddSource(cfRunLoop, source, .commonModes)
        }
        // watchdog:1s 轮询 → 失效后 ≤2s 内重装(ADR-0006)。
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            _ = self?.watchdog.poll()
        }
        lock.withLock { watchdogTimer = timer }
        RunLoop.current.add(timer, forMode: .common)
        RunLoop.current.run()
    }

    // MARK: tap 生命周期

    private static func createTap(inbox: TapInbox) -> (port: CFMachPort, source: CFRunLoopSource)? {
        let mask: CGEventMask =
            (CGEventMask(1) << CGEventType.keyDown.rawValue)
            | (CGEventMask(1) << CGEventType.keyUp.rawValue)
            | (CGEventMask(1) << CGEventType.flagsChanged.rawValue)
        guard
            let port = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .listenOnly, // additive 观察模式:只观察不拦截(ADR-0006)
                eventsOfInterest: mask,
                callback: hotkeyTapCallback,
                userInfo: Unmanaged.passUnretained(inbox).toOpaque()
            ),
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        else { return nil }
        return (port, source)
    }

    /// 立即重新启用被禁的 tap(回调急救 + watchdog enable 钩子共用;不算重装)。
    @discardableResult
    private func emergencyReenable() -> Bool {
        let port = lock.withLock { machPort }
        guard let port else { return false }
        CGEvent.tapEnable(tap: port, enable: true)
        return CGEvent.tapIsEnabled(tap: port)
    }

    /// 重建 tap。watchdog 钩子在 tap 线程上调(此刻 CFRunLoopGetCurrent() 即 tap runloop)。
    private func reinstallTapOnTapThread() {
        lock.lock()
        let oldPort = machPort
        let oldSource = runLoopSource
        machPort = nil
        runLoopSource = nil
        lock.unlock()

        if let oldSource { CFRunLoopRemoveSource(CFRunLoopGetCurrent(), oldSource, .commonModes) }
        if let oldPort { CFMachPortInvalidate(oldPort) }

        guard let (port, source) = Self.createTap(inbox: inbox) else {
            // 重建失败:不静默——记录错误并结束事件流。
            lock.withLock { _lastError = .tapCreationFailed }
            continuation.finish()
            return
        }
        lock.withLock {
            machPort = port
            runLoopSource = source
        }
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
    }
}
