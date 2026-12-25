import AgentCore
import CoreGraphics
import Foundation

/// 定向投递(公开的 `CGEvent.postToPid`):事件直接进目标进程队列,不动物理光标、不抢全局焦点。都没有回执。
/// 不用 SkyLight 与未公开的事件字段
extension CGEventPoster {
    /// 票 A-3:定向投递点击。配方与全局路径同源(hidSystemState)同字段(clickState 递增,票 E2),
    /// 另标上目标进程与它盖住该点的那扇窗口
    public func targetedClick(pid: pid_t, x: Double, y: Double, button: String, clickCount: Int) async -> Bool {
        guard Self.addressable(pid), canPostEvents else { return false }
        let mouseButton: CGMouseButton = button == "right" ? .right : .left
        let types: [CGEventType] = mouseButton == .right
            ? [.rightMouseDown, .rightMouseUp]
            : [.leftMouseDown, .leftMouseUp]
        let source = CGEventSource(stateID: .hidSystemState)
        let position = CGPoint(x: x, y: y)
        let window = Self.windowNumber(pid: pid, at: position)
        var posted = true
        func send(_ event: CGEvent?) {
            guard let event else {
                posted = false
                return
            }
            Self.address(event, to: pid, window: window)
            event.postToPid(pid)
        }
        // 与全局路径同款:先移动(hover 语义),再点击
        send(CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: position, mouseButton: mouseButton))
        try? await Task.sleep(for: .milliseconds(40))
        for pair in Self.clickSequence(types: types, clickCount: clickCount) {
            send(Self.makeClickEvent(source: source, type: pair.type, position: position, button: mouseButton,
                                     clickState: pair.clickState))
            try? await Task.sleep(for: .milliseconds(50))
        }
        return posted
    }

    /// 修饰键写进 flags,不单独发修饰键事件(发了会改到用户正在按的键盘状态)
    public func targetedKeyChord(_ key: String, pid: pid_t) async -> Bool {
        guard Self.addressable(pid), canPostEvents, let chord = KeyChord.parse(key), let main = chord.mainKeyCode else { return false }
        let source = CGEventSource(stateID: .hidSystemState)
        let flags = chord.modifiers.reduce(CGEventFlags()) { $0.union(Self.flags(for: $1)) }
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(main), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(main), keyDown: false) else { return false }
        down.flags = flags
        up.flags = flags
        down.postToPid(pid)
        try? await Task.sleep(for: .milliseconds(30))
        up.postToPid(pid)
        return true
    }

    /// 按 ≤32 字符分段的 unicode 直插
    public func targetedText(_ text: String, pid: pid_t) async -> Bool {
        guard Self.addressable(pid), canPostEvents else { return false }
        let source = CGEventSource(stateID: .hidSystemState)
        var scalars = Array(text.unicodeScalars)
        while !scalars.isEmpty {
            let take = scalars.prefix(32)
            scalars.removeFirst(take.count)
            let units = Array(String(String.UnicodeScalarView(take)).utf16)
            for keyDown in [true, false] {
                guard let event = Self.makeTypeEvent(source: source, keyDown: keyDown) else { return false }
                units.withUnsafeBufferPointer { event.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress) }
                event.postToPid(pid)
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
        return true
    }

    public func targetedScroll(pid: pid_t, x: Double, y: Double, dyLines: Double) async -> Bool {
        guard Self.addressable(pid), canPostEvents, let event = CGEvent(
            scrollWheelEvent2Source: CGEventSource(stateID: .hidSystemState), units: .line, wheelCount: 1,
            wheel1: Int32(dyLines), wheel2: 0, wheel3: 0) else { return false }
        let position = CGPoint(x: x, y: y)
        event.location = position
        Self.address(event, to: pid, window: Self.windowNumber(pid: pid, at: position))
        event.postToPid(pid)
        return true
    }

    /// 定向投递的每个入口都拦:不往 Vela 自己的进程发事件
    static func addressable(_ pid: pid_t) -> Bool { !OwnProcess.owns(pid) }

    /// 标上收件进程与窗口:后台应用靠它认出事件是发给哪扇窗口的
    static func address(_ event: CGEvent, to pid: pid_t, window: Int64?) {
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))
        guard let window else { return }
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: window)
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: window)
    }

    /// pid 盖住该点的最上层普通窗口号(清单前到后);没有 = nil
    static func windowNumber(pid: pid_t, at point: CGPoint) -> Int64? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return nil }
        for window in windows {
            guard window[kCGWindowOwnerPID as String] as? pid_t == pid, window[kCGWindowLayer as String] as? Int == 0,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds), rect.contains(point) else { continue }
            return (window[kCGWindowNumber as String] as? NSNumber)?.int64Value
        }
        return nil
    }
}
