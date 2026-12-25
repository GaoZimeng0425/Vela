import AgentCore
import AppKit
@preconcurrency import ApplicationServices
import Carbon.HIToolbox
import Foundation

/// 一次 AX 写的结果。timedOut(kAXErrorCannotComplete)说的是等回话超时:应用可能晚一点才把它落上
enum AXWriteResult: Sendable {
    case written, failed, timedOut
}

/// 后台打字要读写的那个输入框(真机是目标应用的 AXFocusedUIElement;单测给内存假件)
protocol BackgroundTextElement: Sendable {
    func role() -> String?
    func subrole() -> String?
    func value() -> String?
    func selectedText() -> String?
    func setSelectedText(_ text: String) -> AXWriteResult
    func setValue(_ text: String) -> AXWriteResult
    func selectedRange() -> NSRange?
    func setSelectedRange(_ range: NSRange)
}

protocol BackgroundTextSystem: Sendable {
    /// pid 应用里此刻的焦点元素(应用不在前台也读得到);没有 = nil
    func focusedElement(pid: pid_t) -> (any BackgroundTextElement)?
    /// 这个应用的 AX 写会不会假成功(Electron / CEF / 微信)
    func isAXHostile(pid: pid_t) -> Bool
}

/// 不切前台地往目标应用的焦点输入框里打字(ADR-0015 第 6 条):写选区 → 原本是空的再整写 → 定向发键盘事件,
/// 每一步都读回核对。任何「可能已经落上」的情况都不再补一次,免得打两遍
public struct BackgroundTextWriter: Sendable {
    /// 读回核对的上限:AX 写是同步的,给应用一点刷新时间
    static let writeWait: Duration = .milliseconds(200)
    /// 定向键盘事件没有回执,异步处理,多等一会儿
    static let keyWait: Duration = .milliseconds(500)
    static let pollStep: Duration = .milliseconds(20)

    private static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

    private let system: any BackgroundTextSystem
    private let poster: any EventSynthesizing

    public init(poster: any EventSynthesizing = CGEventPoster()) {
        self.init(system: LiveBackgroundTextSystem(), poster: poster)
    }

    init(system: any BackgroundTextSystem, poster: any EventSynthesizing) {
        self.system = system
        self.poster = poster
    }

    public func type(_ text: String, pid: pid_t, noteExisting: Bool = false) async -> ToolResult {
        guard !OwnProcess.owns(pid) else { return ToolResult(effect: .rejected, detail: "没有执行:不能操作 Vela 自己") }
        guard let field = system.focusedElement(pid: pid) else {
            return Self.notDone("目标应用里没有焦点输入框(可以先 click 那个输入框)")
        }
        // 读不到角色就不能确认不是密码框
        guard let role = field.role() else {
            return ToolResult(effect: .rejected, detail: "没有执行:读不到焦点元素的类型,不能确认不是密码框")
        }
        guard !SecureField.matches(role: role, subrole: field.subrole()) else {
            return ToolResult(effect: .rejected, detail: "目标看起来是密码框,拒绝输入")
        }
        let before = field.value()
        let existing = noteExisting ? Self.existingNote(before, selected: field.selectedText()) : ""
        let result = await write(text, pid: pid, field: field, before: before)
        guard result.ok, !existing.isEmpty else { return result }
        return ToolResult(ok: result.ok, detail: result.detail + existing, image: result.image, effect: result.effect)
    }

    /// 框里原来就有字时说清这次落在哪:模型没指定框(没带 ref),可能不知道里面有东西
    private static func existingNote(_ before: String?, selected: String?) -> String {
        guard let before, !before.isEmpty, before != "\n" else { return "" }
        let how = (selected ?? "").isEmpty ? "接在后面" : "替换了选区"
        return "(输入框里原来就有 \(before.count) 字,这次\(how))"
    }

    private func write(_ text: String, pid: pid_t, field: any BackgroundTextElement, before: String?) async -> ToolResult {
        if !system.isAXHostile(pid: pid) {
            // 选区里本来就是这段文字:写上去值不变,也算落上了
            let alreadyThere = field.selectedText() == text
            // 写报失败 = 没落上,接着试下一步;写成功才读回核对
            switch field.setSelectedText(text) {
            case .written:
                if let settled = await settle(field, from: before, text: text) { return settled }
                if alreadyThere { return Self.done(text) }
            case .timedOut: return await settleLate(field, from: before, text: text)
            case .failed: break
            }
            if before == "" || before == "\n" {
                switch field.setValue(text) {
                case .written: if let settled = await settle(field, from: before, text: text) { return settled }
                case .timedOut: return await settleLate(field, from: before, text: text)
                case .failed: break
                }
            }
        }
        return await typeByKeys(text, pid: pid, field: field, before: before)
    }

    /// 全选:直接设选区并读回核对。不是文本框、读不到值、对不上 = nil(调用方换别的办法;全选重复做无害)
    public func selectAll(pid: pid_t) async -> ToolResult? {
        guard !OwnProcess.owns(pid), let field = system.focusedElement(pid: pid), let role = field.role(), Self.textRoles.contains(role),
              let value = field.value() else { return nil }
        let all = NSRange(location: 0, length: value.utf16.count)
        field.setSelectedRange(all)
        guard field.selectedRange() == all else { return nil }
        return ToolResult(effect: .confirmed, detail: "已全选(后台直接设的选区)")
    }

    /// 焦点是不是密码框(读不到 = false;按键用,打字另有更严的判定)
    public func focusedIsSecure(pid: pid_t) -> Bool {
        guard let field = system.focusedElement(pid: pid) else { return false }
        return SecureField.matches(role: field.role(), subrole: field.subrole())
    }

    /// 写请求超时的:可能晚点才落上,读回等满再补读一次;仍没变就说不准,不再发键盘事件(否则可能打两遍)
    private func settleLate(_ field: any BackgroundTextElement, from before: String?, text: String) async -> ToolResult {
        if let settled = await settle(field, from: before, text: text) { return settled }
        let late = field.value()
        guard late == before else { return late?.contains(text) == true ? Self.done(text) : Self.unverified(text) }
        return Self.unsure
    }

    /// 写完之后:值读不到 = 不知道落没落(不再补);变了 = 落上了;等满没变 = nil(接着试下一步)
    private func settle(_ field: any BackgroundTextElement, from before: String?, text: String) async -> ToolResult? {
        guard before != nil else { return Self.unverified(text) }
        switch await poll(field, for: Self.writeWait, until: { $0 != before }) {
        case .matched: return Self.done(text)
        case .unreadable: return Self.unverified(text)
        case .timedOut: return nil
        }
    }

    private func typeByKeys(_ text: String, pid: pid_t, field: any BackgroundTextElement, before: String?) async -> ToolResult {
        // 前面的写可能慢半拍才落上:先补读,再谈别的
        let late = field.value()
        if late != before { return late?.contains(text) == true ? Self.done(text) : Self.unverified(text) }
        guard !TypedText.hasControlCharacters(text, allowingTab: false) else {
            // 定向发回车在聊天软件里会提前发送;制表符会跳到别的控件,控制字符在终端里是按键
            return Self.notDone("带换行、制表符或控制字符的文字在后台打不进去")
        }
        guard poster.canPostEvents, !poster.secureInputActive else {
            return Self.notDone("发不了键盘事件(没有设备控制权限,或系统安全输入开启中)")
        }
        let sent = await poster.targetedText(text, pid: pid)
        switch await poll(field, for: Self.keyWait, until: { $0 != before && $0.contains(text) }) {
        case .matched: return Self.done(text)
        case .unreadable: return sent ? Self.unverified(text) : Self.notDone("键盘事件没发出去")
        case .timedOut:
            if field.value() != before { return Self.unverified(text) }
            guard sent else { return Self.notDone("键盘事件没发出去") }
            // 事件已经出去了,应用可能只是还没处理:不能说没执行,否则会再打一遍
            return Self.unsure
        }
    }

    private enum PollEnd { case matched, unreadable, timedOut }

    private func poll(_ field: any BackgroundTextElement, for limit: Duration, until done: (String) -> Bool) async -> PollEnd {
        let deadline = ContinuousClock.now + limit
        while true {
            guard let value = field.value() else { return .unreadable }
            if done(value) { return .matched }
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return .timedOut }
            try? await Task.sleep(for: Self.pollStep)
        }
    }

    private static func done(_ text: String) -> ToolResult {
        ToolResult(effect: .confirmed, detail: "已在后台输入 \(text.count) 字")
    }

    private static func unverified(_ text: String) -> ToolResult {
        ToolResult(effect: .delivered, detail: "已在后台输入 \(text.count) 字(没有回执:看下一轮观察确认,别直接再打一遍)")
    }

    private static let unsure = ToolResult(effect: .uncertain,
                                           detail: "发过去了但看不出落没落上,看下一轮观察,别直接再打一遍;确认没有才带 foreground=true")

    private static func notDone(_ why: String) -> ToolResult {
        ToolResult(effect: .rejected, detail: "没有执行:\(why)。先换个后台能做的办法;确实只能前台做,才带 foreground=true")
    }
}

// MARK: - 真实现

struct LiveBackgroundTextSystem: BackgroundTextSystem {
    func focusedElement(pid: pid_t) -> (any BackgroundTextElement)? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1.0)
        guard let focused = AXRead.element(app, kAXFocusedUIElementAttribute) else { return nil }
        AXUIElementSetMessagingTimeout(focused, 1.0)
        return LiveBackgroundTextElement(element: focused)
    }

    func isAXHostile(pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return TextInjector.isAXWriteHostile(AXAppInfo(
            pid: pid, bundleID: app.bundleIdentifier, chromiumFramework: RealAXSystem.hasChromiumFramework(app)))
    }
}

private struct LiveBackgroundTextElement: BackgroundTextElement, @unchecked Sendable {
    let element: AXUIElement

    func role() -> String? { AXRead.value(element, kAXRoleAttribute) as? String }
    func subrole() -> String? { AXRead.value(element, kAXSubroleAttribute) as? String }
    func value() -> String? { AXRead.value(element, kAXValueAttribute) as? String }
    func selectedText() -> String? { AXRead.value(element, kAXSelectedTextAttribute) as? String }

    func setSelectedText(_ text: String) -> AXWriteResult { write(kAXSelectedTextAttribute, text) }

    func setValue(_ text: String) -> AXWriteResult { write(kAXValueAttribute, text) }

    private func write(_ attribute: String, _ text: String) -> AXWriteResult {
        switch AXUIElementSetAttributeValue(element, attribute as CFString, text as CFString) {
        case .success: .written
        case .cannotComplete: .timedOut
        default: .failed
        }
    }

    func selectedRange() -> NSRange? {
        guard let value = AXRead.value(element, kAXSelectedTextRangeAttribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        // swiftlint:disable:next force_cast - 上面核过 CFGetTypeID
        guard AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    func setSelectedRange(_ range: NSRange) {
        var cfRange = CFRange(location: range.location, length: range.length)
        guard let value = AXValueCreate(.cfRange, &cfRange) else { return }
        AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value)
    }
}
