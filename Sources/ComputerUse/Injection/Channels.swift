import Foundation

/// 内部通道协议:三级回落共用。
/// 返回 nil = 本通道未落地,回落下一级;非 nil = 终局结果(含失败原因)。
/// 语义沿用 NemoNoise `tryAXWrite -> InjectionOutcome?` 的「nil 即回落」。
internal protocol InjectionChannel: Sendable {
    func inject(_ text: String) async -> InjectionOutcome?
}

/// 写后读回比对(NemoNoise 同款纯函数):
/// - `true`  — 值变了 → 写入落地;
/// - `false` — 值不变 → 假成功(Electron/微信式静默 no-op),必须降级;
/// - `nil`   — 值读不到 → 结果未知,维持 .success 的信任(回落会双插,不能赌)。
internal enum AXVerification {
    static func axWriteChanged(beforeValue: String?, afterValue: String?) -> Bool? {
        guard let before = beforeValue, let after = afterValue else { return nil }
        return before != after
    }
}

// MARK: - 第 1 级:AX 直写(带前后校验)

/// AX 直写通道。元素访问全部在本 actor 内串行(AXUIElement 非 Sendable)。
internal actor AXChannel: InjectionChannel {
    private let box: AXElementBox

    init(box: AXElementBox) {
        self.box = box
    }

    private var element: any AXElementing { box.element }

    func inject(_ text: String) async -> InjectionOutcome? {
        // 路径 A:kAXSelectedText —— 光标处插入/替换选区(NemoNoise 主路线)
        let beforeA = element.valueText()
        if element.setSelectedText(text) {
            let changedA = AXVerification.axWriteChanged(beforeValue: beforeA, afterValue: element.valueText())
            if changedA == false {
                return nil // 假成功:.success 但值未变 → 回落 paste
            }
            return changedA == true ? .injectedAX : .injectedAXUnverified  // 读不回值 = 信任成功
        }
        // 路径 B:空字段 kAXValue 全量写 —— 只在字段为空时,不覆写用户草稿
        let beforeB = element.valueText()
        if beforeB?.isEmpty == true, element.setValueText(text) {
            let changedB = AXVerification.axWriteChanged(beforeValue: beforeB, afterValue: element.valueText())
            if changedB == false {
                return nil
            }
            return changedB == true ? .injectedAX : .injectedAXUnverified
        }
        return nil
    }

    /// replaceSinceCapture 的 AX 原子替换:选区替换,或先选尾区间再 kAXSelectedText 写入。
    /// 写后读回校验同 inject;读不到值时信任成功(nil → true)。
    func replace(_ text: String, plan: ReplacePlan) async -> Bool {
        let before = element.valueText()
        switch plan {
        case .insertOnly:
            return false // 没有可删的账目,交给通用回落链
        case .replaceSelection:
            guard element.setSelectedText(text) else { return false }
        case .deleteTail(let count):
            guard let value = before else { return false }
            let length = value.utf16.count
            guard count > 0, count <= length else { return false }
            let tail = NSRange(location: length - count, length: count)
            guard element.setSelectedTextRange(tail) else { return false }
            guard element.setSelectedText(text) else {
                collapseSelection(atEndOf: value)
                return false
            }
        }
        let changed = AXVerification.axWriteChanged(beforeValue: before, afterValue: element.valueText()) ?? true
        if !changed, case .deleteTail = plan, let value = before { collapseSelection(atEndOf: value) }
        return changed
    }

    /// 选尾后写入失败:别把已上屏的字留在选中态(下一次写入会把它盖掉),光标收回末尾
    private func collapseSelection(atEndOf value: String) {
        element.setSelectedTextRange(NSRange(location: value.utf16.count, length: 0))
    }
}

// MARK: - 第 2 级:⌘V 合成

/// 粘贴通道的时序参数(生产值为配方;单测用 `.fast` 提速)。
internal struct PasteTiming: Sendable {
    /// 剪贴板写入后、⌘V 前的等待(spike 验证 80ms 让 pasteboard 传播)
    var writeSettleMs: UInt64 = 80
    /// ⌘V 后给目标 app 处理 paste: 的等待(NemoNoise 50ms)
    var pasteSettleMs: UInt64 = 50
    /// 注入返回后延迟恢复剪贴板,避开目标 app 消费 ⌘V 的竞态
    var restoreDelayMs: UInt64 = 250
    /// AXPress 重聚焦后等渲染进程 IPC 稳定(NemoNoise 50ms)
    var refocusSettleMs: UInt64 = 50

    static let production = PasteTiming()
    static let fast = PasteTiming(writeSettleMs: 1, pasteSettleMs: 1, restoreDelayMs: 1,
                                  refocusSettleMs: 1)
}

/// ⌘V 通道:激活目标 → AXPress 重聚焦 → 占用剪贴板租约(无租约才暂存原件)
/// → 写剪贴板(带隐私标记)→ 合成 ⌘V → 顺延还原(最后一次粘贴后才还原原件)。
internal actor PasteChannel: InjectionChannel {
    private let appPID: pid_t?
    private let box: AXElementBox?
    private let pasteboard: any Pasteboarding
    private let lease: PasteboardLease
    private let poster: any EventPosting
    private let system: any AXSystemProviding
    private let timing: PasteTiming

    init(appPID: pid_t?,
         box: AXElementBox?,
         pasteboard: any Pasteboarding,
         lease: PasteboardLease,
         poster: any EventPosting,
         system: any AXSystemProviding,
         timing: PasteTiming) {
        self.appPID = appPID
        self.box = box
        self.pasteboard = pasteboard
        self.lease = lease
        self.poster = poster
        self.system = system
        self.timing = timing
    }

    func inject(_ text: String) async -> InjectionOutcome? {
        guard let pid = appPID else { return .failed(reason: "no_target") }
        guard await system.activateAndWaitFrontmost(pid: pid) else {
            return .failed(reason: "not_frontmost_after_300ms")
        }
        // 没有输入权限时 CGEvent.post 返回成功但事件被静默丢弃,必须前置判定
        guard poster.canPostEvents else {
            return .failed(reason: "input_access_denied")
        }
        // AXPress 把焦点拉回捕获的元素 —— 仅 app 激活不会恢复 Electron 渲染进程
        // 内的逐元素焦点;50ms 让渲染进程 IPC 稳定
        if let element = box?.element {
            element.press()
            try? await Task.sleep(for: .milliseconds(timing.refocusSettleMs))
        }

        lease.acquire(pasteboard)
        // 只要动过剪贴板(写失败也可能已 clearContents),都要安排还原
        defer { lease.scheduleRelease(pasteboard, after: timing.restoreDelayMs) }

        let written = pasteboard.writeConcealed(text)
        lease.markWritten(pasteboard)
        guard written else { return nil } // 写失败 → 回落逐字符
        try? await Task.sleep(for: .milliseconds(timing.writeSettleMs))
        guard poster.postCmdV() else { return nil } // 事件构造失败 → 回落逐字符
        try? await Task.sleep(for: .milliseconds(timing.pasteSettleMs))
        return .injectedPaste
    }
}

// MARK: - 第 3 级:逐字符

/// 逐字符通道:keyboardSetUnicodeString,最稳但最慢(5000 字 ≈ 20s)。
internal actor KeystrokeChannel: InjectionChannel {
    private let poster: any EventPosting

    init(poster: any EventPosting) {
        self.poster = poster
    }

    func inject(_ text: String) async -> InjectionOutcome? {
        await poster.typeText(text)
        return .injectedKeystroke
    }
}
