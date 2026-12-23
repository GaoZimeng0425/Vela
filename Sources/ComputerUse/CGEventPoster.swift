import AgentCore
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation

// MARK: - 输入合成抽象(注入点:单测记参数不发事件)

/// 键鼠事件合成抽象(CGEvent 真实现;单测注入假发射器)。
public protocol EventSynthesizing: Sendable {
    /// 前置判定:合成权限不可用(AXIsProcessTrusted == false)时工具应失败而非静默。
    var canPostEvents: Bool { get }
    /// 按键序列:修饰键 flagsChanged 逐个按住 → 主键 down/up → 修饰键逆序松开。
    /// `key` 形如 "enter" / "cmd+q" / "ctrl+shift+tab"。
    func pressKeyChord(_ key: String) async -> Bool
    /// 全局点坐标点击(left/right,clickCount 1=单击 2=双击)。
    func click(x: Double, y: Double, button: String, clickCount: Int) async -> Bool
    /// 鼠标移动到全局点坐标。
    func moveMouse(x: Double, y: Double) async -> Bool
    /// 滚轮:dy 正=向上滚(内容上移视角按 macOS 惯例,负=下滚)。
    func scroll(dyLines: Double) async -> Bool
    /// 票 A-3:定向投递点击(postToPid)——事件直接进目标进程队列,不动物理光标、
    /// 不抢全局焦点。AppKit 应用有效;Chromium 系可能静默忽略,调用方按 delivered
    /// (无回执)回报。必须是 requirement 才有动态派发(踩坑记录:只放 extension
    /// 时所有调用静默走默认实现,真实现/假件全都不生效)。
    func targetedClick(pid: pid_t, x: Double, y: Double, button: String, clickCount: Int) async -> Bool
    /// 票 A-3:系统 Secure Input 开启中(某处密码框持焦点)——合成键盘事件会被
    /// 系统静默丢弃,发布前必须检测并诚实回报。
    var secureInputActive: Bool { get }
}

extension EventSynthesizing {
    /// 默认实现:不支持定向投递(调用方回落全局路径)
    public func targetedClick(pid: pid_t, x: Double, y: Double, button: String, clickCount: Int) async -> Bool { false }

    /// 默认实现:未开启(真实现查 Carbon IsSecureEventInputEnabled)
    public var secureInputActive: Bool { false }
}

/// 打字注入抽象:真实现走 TextInjector 三级回落(组装层注入),单测给假。
public protocol TextTyping: Sendable {
    func type(_ text: String) async -> ToolResult
}

/// TextTyping 的键盘兜底实现:逐字符 keyboardSetUnicodeString(0xCC)。
/// 组装层通常注入 TextInjector 版(AX 直写→⌘V→逐字符);这里提供无依赖默认。
public struct RealKeyboardTyping: TextTyping {
    private let poster: EventSynthesizing

    public init(poster: EventSynthesizing = CGEventPoster()) {
        self.poster = poster
    }

    public func type(_ text: String) async -> ToolResult {
        guard poster.canPostEvents else { return ToolResult(effect: .rejected, detail: "没有设备控制权限,打不了字") }
        guard !poster.secureInputActive else {
            return ToolResult(effect: .rejected, detail: "系统安全输入开启中(可能有密码框持有焦点),键盘输入会被丢弃")
        }
        let ok = await Self.typeUnicode(text, poster: poster)
        // CGEvent 无回执 → delivered;多段中途失败可能已部分上屏 → uncertain(评审 A-2 P2-2)
        return ok ? ToolResult(effect: .delivered, detail: "已输入 \(text.count) 字")
            : ToolResult(ok: false, detail: "键盘输入失败", effect: .uncertain)
    }

    /// 分批 0xCC:一次挂全串对部分 app 不可靠,按 ≤32 字符分段发。
    static func typeUnicode(_ text: String, poster: EventSynthesizing) async -> Bool {
        var all = true
        var scalars = Array(text.unicodeScalars)
        while !scalars.isEmpty {
            let take = scalars.prefix(32)
            scalars.removeFirst(take.count)
            if await poster.pressKeyChord("type:\(String(String.UnicodeScalarView(take)))") { continue }
            all = false
        }
        return all
    }
}

// MARK: - CGEvent 真实现

/// CGEvent 合成真实现。配方 = hidSystemState 源 + cghidEventTap
/// (ADR-0007 注入配方同源,真机验证过)。
public struct CGEventPoster: EventSynthesizing {
    public init() {}

    public var canPostEvents: Bool { AXIsProcessTrustedWithOptions(nil) }

    /// 票 A-3:系统 Secure Input(密码框持焦点时开启)——合成键盘事件会被系统丢弃
    public var secureInputActive: Bool { IsSecureEventInputEnabled() }

    /// 票 A-3:定向投递点击(postToPid)——不动物理光标、不抢全局焦点。
    /// 配方与全局路径同源(hidSystemState)同字段(clickState 递增,票 E2),
    /// 仅投递口从 cghidEventTap 换成 postToPid。
    public func targetedClick(pid: pid_t, x: Double, y: Double, button: String, clickCount: Int) async -> Bool {
        guard canPostEvents else { return false }
        let mouseButton: CGMouseButton = button == "right" ? .right : .left
        let types: [CGEventType] = mouseButton == .right
            ? [.rightMouseDown, .rightMouseUp]
            : [.leftMouseDown, .leftMouseUp]
        let source = CGEventSource(stateID: .hidSystemState)
        let position = CGPoint(x: x, y: y)
        var posted = true
        // 与全局路径同款:先移动(hover 语义),再点击
        if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: position, mouseButton: mouseButton) {
            move.postToPid(pid)
        } else {
            posted = false
        }
        try? await Task.sleep(for: .milliseconds(40))
        for pair in Self.clickSequence(types: types, clickCount: clickCount) {
            if let event = Self.makeClickEvent(source: source, type: pair.type, position: position, button: mouseButton, clickState: pair.clickState) {
                event.postToPid(pid)
            } else {
                posted = false
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return posted
    }

    public func pressKeyChord(_ key: String) async -> Bool {
        guard canPostEvents else { return false }
        // "type:文字" 语法:逐字符 unicode 直插(RealKeyboardTyping 用)
        if key.hasPrefix("type:") {
            return await Self.typeChunk(String(key.dropFirst(5)))
        }
        let chord = KeyChord.parse(key)
        guard let chord else { return false }
        // 修饰键按下(flagsChanged 或带 flags 的空转 keyDown 均可;此处用
        // 修饰键 keycode 的 keyDown 事件——系统会合成 flagsChanged)
        let source = CGEventSource(stateID: .hidSystemState)
        var ok = true
        for mod in chord.modifiers {
            guard let keyCode = Self.modifierKeyCode(mod) else { continue }
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: true) else {
                ok = false
                continue
            }
            down.post(tap: .cghidEventTap)
            try? await Task.sleep(for: .milliseconds(20))
        }
        if let main = chord.mainKeyCode {
            let flags = chord.modifiers.reduce(CGEventFlags()) { $0.union(Self.flags(for: $1)) }
            let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(main), keyDown: true)
            let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(main), keyDown: false)
            down?.flags = flags
            up?.flags = flags
            down?.post(tap: .cghidEventTap)
            try? await Task.sleep(for: .milliseconds(30))
            up?.post(tap: .cghidEventTap)
            ok = ok && down != nil && up != nil
        }
        for mod in chord.modifiers.reversed() {
            guard let keyCode = Self.modifierKeyCode(mod) else { continue }
            guard let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: false) else {
                ok = false
                continue
            }
            up.post(tap: .cghidEventTap)
            try? await Task.sleep(for: .milliseconds(20))
        }
        return ok
    }

    public func click(x: Double, y: Double, button: String, clickCount: Int) async -> Bool {
        guard canPostEvents else { return false }
        let mouseButton: CGMouseButton = button == "right" ? .right : .left
        let types: [CGEventType] = mouseButton == .right
            ? [.rightMouseDown, .rightMouseUp]
            : [.leftMouseDown, .leftMouseUp]
        let source = CGEventSource(stateID: .hidSystemState)
        let position = CGPoint(x: x, y: y)
        var posted = true
        // 先移动到位(点击事件自带坐标,但移动让 hover 状态正确)
        if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: position, mouseButton: mouseButton) {
            move.post(tap: .cghidEventTap)
        } else {
            posted = false
        }
        try? await Task.sleep(for: .milliseconds(40))
        for pair in Self.clickSequence(types: types, clickCount: clickCount) {
            if let event = Self.makeClickEvent(source: source, type: pair.type, position: position, button: mouseButton, clickState: pair.clickState) {
                event.post(tap: .cghidEventTap)
            } else {
                posted = false
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return posted // 票 A-2:事件构造失败不再谎报成功
    }

    /// 击数 → (事件类型, clickState) 序列:单击 = down/up(1);双击 = down/up(1), down/up(2)。
    /// 抽纯函数便于断言配对(评审 E 票 P1)。
    static func clickSequence(types: [CGEventType], clickCount: Int) -> [(type: CGEventType, clickState: Int)] {
        (0..<max(1, clickCount)).flatMap { round in
            types.map { (type: $0, clickState: round + 1) }
        }
    }

    /// 构造一次鼠标事件并盖上 click state(票 E2:macOS 靠 mouseEventClickState 字段
    /// 把连续点击判成双击/三击,缺了它双击=两次独立单击)。抽出便于单测断言字段。
    static func makeClickEvent(
        source: CGEventSource?, type: CGEventType, position: CGPoint, button: CGMouseButton, clickState: Int
    ) -> CGEvent? {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: position, mouseButton: button) else {
            return nil
        }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
        return event
    }

    public func moveMouse(x: Double, y: Double) async -> Bool {
        guard canPostEvents else { return false }
        guard let event = CGEvent(
            mouseEventSource: CGEventSource(stateID: .hidSystemState),
            mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: x, y: y), mouseButton: .left
        ) else { return false } // 票 A-2:构造失败不再谎报成功
        event.post(tap: .cghidEventTap)
        return true
    }

    public func scroll(dyLines: Double) async -> Bool {
        guard canPostEvents else { return false }
        // 离散滚轮;dy1 正=向上(Cocoa 惯例)
        guard let event = CGEvent(
            scrollWheelEvent2Source: CGEventSource(stateID: .hidSystemState),
            units: .line,
            wheelCount: 1,
            wheel1: Int32(dyLines),
            wheel2: 0,
            wheel3: 0
        ) else {
            return false // 票 A-2:构造失败不再谎报成功
        }
        event.post(tap: .cghidEventTap)
        return true
    }

    // MARK: type: 分支(单事件 unicode 直插)

    private static func typeChunk(_ text: String) async -> Bool {
        let source = CGEventSource(stateID: .hidSystemState)
        // UniChar(UInt16)数组:keyboardSetUnicodeString 要 UTF-16 码元
        let units = Array(text.utf16)
        var ok = true
        for keyDown in [true, false] {
            guard let event = Self.makeTypeEvent(source: source, keyDown: keyDown) else {
                ok = false // 票 A-2:构造失败不再谎报成功
                continue
            }
            units.withUnsafeBufferPointer { buffer in
                event.keyboardSetUnicodeString(
                    stringLength: buffer.count,
                    unicodeString: buffer.baseAddress)
            }
            event.post(tap: .cghidEventTap)
            try? await Task.sleep(for: .milliseconds(8))
        }
        return ok
    }

    /// 构造 unicode 直插的键事件(票 E3:显式清空 flags——HIDSystemState 源会继承
    /// 用户物理按住的修饰键,不清则打字变快捷键;与 TextInjector 的 RealEventPoster
    /// 配方对齐)。抽出便于单测断言 flags。
    static func makeTypeEvent(source: CGEventSource?, keyDown: Bool) -> CGEvent? {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: keyDown) else {
            return nil
        }
        event.flags = []
        return event
    }

    // MARK: 修饰键/flags 映射

    static func modifierKeyCode(_ mod: KeyChord.Modifier) -> UInt8? {
        switch mod {
        case .command: return 0x37
        case .shift: return 0x38
        case .option: return 0x3A
        case .control: return 0x3B
        case .function: return 0x3F
        }
    }

    static func flags(for mod: KeyChord.Modifier) -> CGEventFlags {
        switch mod {
        case .command: return .maskCommand
        case .shift: return .maskShift
        case .option: return .maskAlternate
        case .control: return .maskControl
        case .function: return .maskSecondaryFn
        }
    }
}
