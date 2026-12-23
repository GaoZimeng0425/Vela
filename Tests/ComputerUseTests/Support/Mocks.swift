import AppKit
import Foundation
import Testing
import TestWaits
@testable import ComputerUse

// MARK: - In-memory AX 元素(systemWide/focused 元素树的 mock 侧)

/// 自建 in-memory AXElement:带光标/选区的文本字段模型。
/// 行为开关模拟真机坑:`dropsSelectedTextWrites` = Electron 式假成功
/// (ack .success 但不落地)、`*_Fails` = 拒写。
final class MockAXElement: AXElementing, @unchecked Sendable {
    private let lock = NSLock()

    // 字段模型
    var value: String?
    /// UTF-16 光标偏移;nil = 末尾
    var caret: Int?
    /// 活动选区(UTF-16 区间)
    var selectionRange: NSRange?
    var subrole: String?

    // 行为开关
    var setSelectedTextFails = false
    var dropsSelectedTextWrites = false
    var setValueTextFails = false
    var dropsValueWrites = false
    var setSelectedTextRangeFails = false
    /// 读回永远读不到(模拟 AX 值不可读)→ 写 ack 但验证拿不到值 = 未验证档
    var valueReadsNil = false

    // 调用轨迹
    private(set) var operations: [String] = []

    init(value: String? = "", subrole: String? = nil) {
        self.value = value
        self.subrole = subrole
    }

    // MARK: AXElementing

    func valueText() -> String? {
        lock.withLock {
            operations.append("readValue")
            return valueReadsNil ? nil : value
        }
    }

    func selectedText() -> String? {
        lock.withLock {
            operations.append("readSelected")
            guard let range = selectionRange, range.length > 0, let value else { return nil }
            return Self.substring(of: value, range: range)
        }
    }

    @discardableResult
    func setSelectedText(_ text: String) -> Bool {
        lock.withLock {
            operations.append("writeSelected")
            guard !setSelectedTextFails else { return false }
            guard !dropsSelectedTextWrites else { return true } // 假成功:ack 但不落地
            let v = value ?? ""
            if let range = selectionRange, range.length > 0,
               let clamped = Self.clamp(range, in: v) {
                value = Self.replace(range: clamped, in: v, with: text)
                selectionRange = nil
                caret = clamped.location + text.utf16.count
            } else {
                let c = min(caret ?? v.utf16.count, v.utf16.count)
                let units = Array(v.utf16)
                let head = String(decoding: units[0..<c], as: UTF16.self)
                let tail = String(decoding: units[c...], as: UTF16.self)
                value = head + text + tail
                caret = c + text.utf16.count
            }
            return true
        }
    }

    @discardableResult
    func setValueText(_ text: String) -> Bool {
        lock.withLock {
            operations.append("writeValue")
            guard !setValueTextFails else { return false }
            guard !dropsValueWrites else { return true }
            value = text
            caret = nil
            selectionRange = nil
            return true
        }
    }

    @discardableResult
    func setSelectedTextRange(_ range: NSRange) -> Bool {
        lock.withLock {
            operations.append("writeSelectedRange")
            guard !setSelectedTextRangeFails else { return false }
            selectionRange = range
            return true
        }
    }

    func subroleText() -> String? {
        lock.withLock {
            operations.append("readSubrole")
            return subrole
        }
    }

    @discardableResult
    func press() -> Bool {
        lock.withLock {
            operations.append("press")
            return true
        }
    }

    // MARK: UTF-16 helpers

    private static func clamp(_ range: NSRange, in s: String) -> NSRange? {
        let len = s.utf16.count
        guard range.location <= len else { return nil }
        return NSRange(location: range.location, length: min(range.length, len - range.location))
    }

    private static func substring(of s: String, range r: NSRange) -> String? {
        guard let c = clamp(r, in: s), c.length > 0 else { return nil }
        let units = Array(s.utf16)
        return String(decoding: units[c.location..<c.location + c.length], as: UTF16.self)
    }

    private static func replace(range r: NSRange, in s: String, with replacement: String) -> String {
        let units = Array(s.utf16)
        let head = String(decoding: units[0..<r.location], as: UTF16.self)
        let tail = String(decoding: units[(r.location + r.length)...], as: UTF16.self)
        return head + replacement + tail
    }
}

// MARK: - 聚焦树 / 前台 app 的 mock

final class MockAXSystem: AXSystemProviding, @unchecked Sendable {
    private let lock = NSLock()

    var appInfo: AXAppInfo
    var focused: MockAXElement?
    /// activateAndWaitFrontmost 的返回(false → not_frontmost 失败)
    var activateResult = true
    private(set) var activateWaitCalls: [pid_t] = []

    init(appInfo: AXAppInfo = AXAppInfo(pid: 4242, bundleID: "com.apple.TextEdit", chromiumFramework: false),
         focused: MockAXElement? = nil) {
        self.appInfo = appInfo
        self.focused = focused
    }

    func focusedElement() -> AXElementBox? {
        lock.withLock { focused.map { AXElementBox($0) } }
    }

    func frontmostAppInfo() -> AXAppInfo? {
        lock.withLock { appInfo }
    }

    func activateAndWaitFrontmost(pid: pid_t) async -> Bool {
        lock.withLock { activateWaitCalls.append(pid) }
        return activateResult
    }
}

// MARK: - 事件合成 mock(单测只记录决策,不测事件效果)

final class MockEventPoster: EventPosting, @unchecked Sendable {
    private let lock = NSLock()
    var canPostEvents = true
    var cmdVResult = true

    private(set) var cmdVCount = 0
    private(set) var typedTexts: [String] = []
    private(set) var backspacesPosted = 0
    /// 接上剪贴板 mock 后,记下每次 ⌘V 那一刻剪贴板里的文字(= 真正粘出去的内容)
    var pasteSource: MockPasteboard?
    private(set) var pastedTexts: [String] = []

    @discardableResult
    func postCmdV() -> Bool {
        let pasted = pasteSource?.currentText
        return lock.withLock {
            cmdVCount += 1
            if let pasted { pastedTexts.append(pasted) }
            return cmdVResult
        }
    }

    func typeText(_ text: String) async {
        lock.withLock { typedTexts.append(text) }
    }

    func postBackspaces(_ count: Int) async {
        lock.withLock { backspacesPublished(count) }
    }

    private func backspacesPublished(_ count: Int) {
        backspacesPosted += max(count, 0)
    }
}

// MARK: - 剪贴板 mock

final class MockPasteboard: Pasteboarding, @unchecked Sendable {
    private let lock = NSLock()

    private var current: [PasteboardEntry]
    private var changes = 0
    var writeShouldFail = false

    private(set) var writeCalls: [String] = []
    private(set) var snapshotCount = 0
    private(set) var restored: [PasteboardSnapshot] = []
    private(set) var lastDeclaredTypes: [String] = []
    /// 等还原次数到某个数的一方(`waitForRestores`)
    private var restoreWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    init(initial: [PasteboardEntry] = [
        PasteboardEntry(type: "public.utf8-plain-text", data: Data("旧剪贴板内容".utf8)),
    ]) {
        current = initial
    }

    func snapshotAllTypes() -> PasteboardSnapshot {
        lock.withLock {
            snapshotCount += 1
            return PasteboardSnapshot(entries: current)
        }
    }

    @discardableResult
    func writeConcealed(_ text: String) -> Bool {
        lock.withLock {
            writeCalls.append(text)
            guard !writeShouldFail else { return false }
            lastDeclaredTypes = [
                NSPasteboard.PasteboardType.string.rawValue,
                PasteboardMarkers.concealed,
                PasteboardMarkers.transient,
            ]
            current = [PasteboardEntry(type: NSPasteboard.PasteboardType.string.rawValue, data: Data(text.utf8))]
            changes += 1
            return true
        }
    }

    func restore(_ snapshot: PasteboardSnapshot) {
        let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            restored.append(snapshot)
            current = snapshot.entries
            changes += 1
            let done = restoreWaiters.filter { $0.count <= restored.count }
            restoreWaiters.removeAll { $0.count <= restored.count }
            return done.map(\.continuation)
        }
        ready.forEach { $0.resume() }
    }

    /// 等到还原过 `count` 次(已到则立即返回);还原落地即放行,不按时长。
    /// 实现退化、还原一直不落地时到点记一条失败(记在调用处),不再挂住
    func waitForRestores(_ count: Int, sourceLocation: SourceLocation = #_sourceLocation) async {
        _ = await TestWaits.bounded(sourceLocation: sourceLocation) { await self.unboundedWaitForRestores(count) }
    }

    private func unboundedWaitForRestores(_ count: Int) async {
        await withCheckedContinuation { continuation in
            let now = lock.withLock { () -> Bool in
                if restored.count >= count { return true }
                restoreWaiters.append((count, continuation))
                return false
            }
            if now { continuation.resume() }
        }
    }

    var changeCount: Int { lock.withLock { changes } }

    /// 模拟用户自己复制了一段文字
    func userCopies(_ text: String) {
        lock.withLock {
            current = [PasteboardEntry(type: "public.utf8-plain-text", data: Data(text.utf8))]
            changes += 1
        }
    }

    var restoreCount: Int { lock.withLock { restored.count } }
    var currentText: String {
        lock.withLock { current.first { $0.type == "public.utf8-plain-text" }?.data.flatMap { String(data: $0, encoding: .utf8) } ?? "" }
    }

    var currentEntries: [PasteboardEntry] { lock.withLock { current } }
}

// MARK: - 测试用装配

/// 快速装配一台注入器 + 全套 mock。timing 用 .fast 提速(配方常量不动,
/// 只缩单测等待)。
func makeInjector(
    element: MockAXElement? = MockAXElement(),
    appInfo: AXAppInfo = AXAppInfo(pid: 4242, bundleID: "com.apple.TextEdit", chromiumFramework: false)
) -> (injector: TextInjector, element: MockAXElement?, system: MockAXSystem, pasteboard: MockPasteboard, poster: MockEventPoster) {
    let system = MockAXSystem(appInfo: appInfo, focused: element)
    let pasteboard = MockPasteboard()
    let poster = MockEventPoster()
    let injector = TextInjector(system: system,
                                pasteboard: pasteboard,
                                poster: poster,
                                timing: .fast)
    return (injector, element, system, pasteboard, poster)
}

/// 手动的还原排期:注入器安排的「延迟后还原」先记着,测试调 `runAll()` 时才按安排顺序就地执行。
/// 还原与跳过都在 runAll 返回前做完,不靠等时长
final class ManualRestoreSchedule: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [@Sendable () -> Void] = []

    var schedule: PasteboardLease.ReleaseScheduling {
        { [self] _, work in lock.withLock { pending.append(work) } }
    }

    var pendingCount: Int { lock.withLock { pending.count } }

    func runAll() {
        let works = lock.withLock { () -> [@Sendable () -> Void] in
            defer { pending.removeAll() }
            return pending
        }
        works.forEach { $0() }
    }
}

/// 等异步还原落地(restoreDelayMs 后触发):等 mock 的还原信号,失败记在调用处。
func waitUntilRestore(_ pasteboard: MockPasteboard, count: Int = 1,
                      sourceLocation: SourceLocation = #_sourceLocation) async {
    await pasteboard.waitForRestores(count, sourceLocation: sourceLocation)
}
