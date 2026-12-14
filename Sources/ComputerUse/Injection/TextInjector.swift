import AppKit
@preconcurrency import ApplicationServices
import Foundation

/// 文本注入器(spec §4.5 / ADR-0007):三级回落
/// AX 直写(前后校验)→ ⌘V(hidSystemState 配方)→ 逐字符(0xCC)。
/// axHostile(Electron/微信)前置跳过 AX;安全字段跳过并上报 `skippedSecureField`;
/// 粘贴通道动过剪贴板后异步延迟恢复。
/// 听写中途的部分结果只走 AX(`injectLive`/`replaceLiveSinceCapture`);
/// 不能 AX 直写的目标改为松手后一次输入,一轮听写最多动一次剪贴板。
///
/// 并发:captureTarget 是同步协议要求(真 AX/NSWorkspace 调用本就是同步 C API),
/// 因此捕获态用锁保护;AX 元素句柄只在通道 actor 内被访问(串行)。
/// inject/replaceSinceCapture 预期由调用方(Session)串行发起。
public final class TextInjector: TextInjecting, @unchecked Sendable {
    private let system: any AXSystemProviding
    private let pasteboard: any Pasteboarding
    private let poster: any EventPosting
    private let timing: PasteTiming
    private let maxTextLength: Int

    private let lock = NSLock()
    private var captured: Captured?
    /// 跨注入共享:连续粘贴只暂存一次原件、最后一次后才还原
    private let pasteLease: PasteboardLease

    private struct Captured {
        let appPID: pid_t?
        let box: AXElementBox?
        let hostileToAX: Bool
        let secure: Bool
        var injectedUTF16Count: Int
    }

    /// Bundle IDs known to silently reject AX writes. Mixed origins: Electron
    /// apps (Slack, VSCode, Discord) and Chinese hybrid apps (WeChat). For
    /// Electron, `chromiumFramework` also catches unlisted apps —— framework
    /// detection lives in the provider.
    private static let axHostileBundleIDs: Set<String> = [
        "com.tinyspeck.slackmacgap",        // Slack            (Electron)
        "com.microsoft.VSCode",              // VS Code          (Electron)
        "com.hnc.Discord",                   // Discord          (Electron)
        "notion.id",                         // Notion           (Electron)
        "com.figma.Desktop",                 // Figma            (Electron)
        "com.linear",                        // Linear           (Electron)
        "com.github.GitHubClient",           // GitHub Desktop   (Electron)
        "com.tencent.xinWeChat",             // WeChat for Mac   (hybrid native)
    ]

    public convenience init() {
        self.init(system: RealAXSystem(),
                  pasteboard: SystemPasteboard(),
                  poster: RealEventPoster(),
                  timing: .production)
    }

    internal init(system: any AXSystemProviding,
                  pasteboard: any Pasteboarding,
                  poster: any EventPosting,
                  timing: PasteTiming,
                  maxTextLength: Int = 5_000,
                  scheduleRestore: @escaping PasteboardLease.ReleaseScheduling = PasteboardLease.sleepThenRun) {
        self.pasteLease = PasteboardLease(schedule: scheduleRestore)
        self.system = system
        self.pasteboard = pasteboard
        self.poster = poster
        self.timing = timing
        self.maxTextLength = maxTextLength
    }

    // MARK: - 捕获

    public func captureTarget() {
        let info = system.frontmostAppInfo()
        let box = system.focusedElement()
        let hostile = info.map(Self.isAXWriteHostile) ?? false
        let secure = box?.element.subroleText() == kAXSecureTextFieldSubrole
        lock.withLock {
            captured = Captured(appPID: info?.pid,
                                box: box,
                                hostileToAX: hostile,
                                secure: secure,
                                injectedUTF16Count: 0)
        }
    }

    internal static func isAXWriteHostile(_ info: AXAppInfo) -> Bool {
        if let id = info.bundleID, axHostileBundleIDs.contains(id) { return true }
        return info.chromiumFramework
    }

    // MARK: - 注入

    public func inject(_ text: String) async -> InjectionOutcome {
        guard text.count <= maxTextLength else {
            return .failed(reason: "text_too_long_\(text.count)")
        }
        guard let cap = copyCaptured() else { return .failed(reason: "no_target") }
        if cap.secure { return .skippedSecureField }

        let outcome = await runFallbackChain(text, cap: cap)
        if Self.isInjected(outcome) {
            lock.withLock { captured?.injectedUTF16Count += text.utf16.count }
        }
        return outcome
    }

    /// 听写终稿:删除自 capture 以来注入的部分结果,写入终稿。
    /// 删除策略:AX 可读时用实况(选区优先,否则按账本末尾删除并按当前值钳制);
    /// AX 不可用/假成功时事件兜底(连发退格)再走通用回落链。
    public func replaceSinceCapture(with text: String) async -> InjectionOutcome {
        guard text.count <= maxTextLength else {
            return .failed(reason: "text_too_long_\(text.count)")
        }
        guard var cap = copyCaptured() else { return .failed(reason: "no_target") }
        if cap.secure { return .skippedSecureField }

        // 1) 删除区间规划
        let plan: ReplacePlan
        if let element = cap.box?.element {
            // 读是安全的(即使 axHostile);假成功只发生在写
            plan = ReplacementPlanner.plan(injectedUTF16Count: cap.injectedUTF16Count,
                                           currentValue: element.valueText(),
                                           selectedText: element.selectedText())
        } else if cap.injectedUTF16Count > 0 {
            plan = .deleteTail(count: cap.injectedUTF16Count) // 无元素可读,信任账本
        } else {
            plan = .insertOnly
        }

        // 2) AX 原子替换(仅非 hostile 目标;失败/假成功 → 事件兜底)
        if let box = cap.box, !cap.hostileToAX, plan != .insertOnly {
            let axChannel = AXChannel(box: box)
            if await axChannel.replace(text, plan: plan) {
                cap.injectedUTF16Count = text.utf16.count
                storeBookkeeping(cap)
                // replace 的读回在 Channels 里「读不到值 ?? true」信任成功(未拆验证档,
                // 与 inject 路径不对称;评审 A-2 P2-1 留档,只被听写终稿消费,不进模型)
                return .injectedAX
            }
        }

        // 3) 事件兜底删除 + 通用回落链
        let backspaces: Int
        switch plan {
        case .insertOnly: backspaces = 0
        case .replaceSelection(let n): backspaces = n
        case .deleteTail(let n): backspaces = n
        }
        if backspaces > 0 {
            guard poster.canPostEvents else { return .failed(reason: "input_access_denied") }
            await poster.postBackspaces(backspaces)
        }
        let outcome = await runFallbackChain(text, cap: cap)
        if Self.isInjected(outcome) {
            // 替换语义:账目重置为终稿长度,支持再次 finalize
            cap.injectedUTF16Count = text.utf16.count
            storeBookkeeping(cap)
        }
        return outcome
    }

    // MARK: - 听写中途上屏(仅 AX)

    public func injectLive(_ text: String) async -> Bool {
        guard text.count <= maxTextLength, var cap = copyCaptured(),
              let box = liveBox(cap) else { return false }
        guard await AXChannel(box: box).inject(text)?.isAXLanded == true else { return false }
        cap.injectedUTF16Count += text.utf16.count
        storeBookkeeping(cap)
        return true
    }

    public func replaceLiveSinceCapture(with text: String) async -> Bool {
        guard text.count <= maxTextLength, var cap = copyCaptured(),
              let box = liveBox(cap) else { return false }
        let plan = ReplacementPlanner.plan(injectedUTF16Count: cap.injectedUTF16Count,
                                           currentValue: box.element.valueText(),
                                           selectedText: box.element.selectedText())
        let landed: Bool
        if plan == .insertOnly {
            landed = await AXChannel(box: box).inject(text)?.isAXLanded ?? false
        } else {
            landed = await AXChannel(box: box).replace(text, plan: plan)
        }
        guard landed else { return false }
        cap.injectedUTF16Count = text.utf16.count
        storeBookkeeping(cap)
        return true
    }

    /// 能实时上屏的目标:有可写元素、AX 可信、非安全字段
    private func liveBox(_ cap: Captured) -> AXElementBox? {
        guard !cap.secure, !cap.hostileToAX else { return nil }
        return cap.box
    }

    // MARK: - 回落链

    private func runFallbackChain(_ text: String, cap: Captured) async -> InjectionOutcome {
        var channels: [any InjectionChannel] = []
        if let box = cap.box, !cap.hostileToAX {
            channels.append(AXChannel(box: box))
        }
        channels.append(PasteChannel(appPID: cap.appPID,
                                     box: cap.box,
                                     pasteboard: pasteboard,
                                     lease: pasteLease,
                                     poster: poster,
                                     system: system,
                                     timing: timing))
        channels.append(KeystrokeChannel(poster: poster))
        for channel in channels {
            if let result = await channel.inject(text) { return result }
        }
        return .failed(reason: "all_channels_failed")
    }

    // MARK: - 私有

    private func copyCaptured() -> Captured? {
        lock.withLock { captured }
    }

    private func storeBookkeeping(_ cap: Captured) {
        lock.withLock { captured = cap }
    }

    private static func isInjected(_ outcome: InjectionOutcome) -> Bool {
        switch outcome {
        case .injectedAX, .injectedAXUnverified, .injectedPaste, .injectedKeystroke: return true
        case .skippedSecureField, .failed: return false
        }
    }
}

extension InjectionOutcome {
    /// AX 通道落地(验证与否都算:live 上屏信任写成功,与拆档前行为一致)
    var isAXLanded: Bool { self == .injectedAX || self == .injectedAXUnverified }
}
