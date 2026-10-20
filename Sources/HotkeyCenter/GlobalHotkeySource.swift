import Foundation
import KeyboardShortcuts

/// HotkeySourcing 真实现(ADR-0012):KeyboardShortcuts 注册用户录制的三个组合(Carbon 全局热键,
/// 独占、无需权限),按下 / 松开喂给按住手势引擎,有待定按下就在截止时刻补一个 tick。
/// 判定全在 `HotkeyEngine`(纯逻辑单测);本类只做接线,真机验证。
@MainActor
public final class GlobalHotkeySource: HotkeySourcing {
    public let events: AsyncStream<HotkeyEvent>

    private let continuation: AsyncStream<HotkeyEvent>.Continuation
    private var engine: HotkeyEngine
    private var listeners: [Task<Void, Never>] = []
    private var tickTask: Task<Void, Never>?

    public init(config: HotkeyEngine.Config = HotkeyEngine.Config()) {
        (events, continuation) = AsyncStream.makeStream(of: HotkeyEvent.self)
        engine = HotkeyEngine(config: config)
        listeners = HotkeyAction.allCases.map { action in
            Task { [weak self] in
                for await type in KeyboardShortcuts.events(for: action.registrationName) {
                    self?.handle(type, of: action)
                }
            }
        }
    }

    public func reconfigure(_ config: HotkeyEngine.Config) {
        engine.reconfigure(config)
    }

    public func releaseAll() {
        emit(engine.releaseAll(at: Self.nowMs()))
    }

    private func handle(_ type: KeyboardShortcuts.EventType, of action: HotkeyAction) {
        let now = Self.nowMs()
        emit(type == .keyDown ? engine.keyDown(action, at: now) : engine.keyUp(action, at: now))
    }

    private func emit(_ events: [HotkeyEvent]) {
        events.forEach { continuation.yield($0) }
        scheduleTick()
    }

    /// 截止时刻喂 tick;早到的 tick 引擎会忽略,`emit` 里按新截止重排。
    private func scheduleTick() {
        tickTask?.cancel()
        guard let deadline = engine.nextDeadlineMs else { return }
        let now = Self.nowMs()
        let delayMs = deadline > now ? deadline - now : 0
        tickTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs + 1))  // +1:落在截止之后,免得早到再排一轮
            guard !Task.isCancelled, let self else { return }
            self.emit(self.engine.tick(at: Self.nowMs()))
        }
    }

    private static func nowMs() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1_000_000
    }
}
