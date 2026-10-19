import ApplicationServices
import CoreGraphics
import Foundation
import AgentCore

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
        guard poster.canPostEvents else { return .failure("没有设备控制权限,打不了字") }
        let ok = await Self.typeUnicode(text, poster: poster)
        return ok ? .success("已输入 \(text.count) 字") : .failure("键盘输入失败")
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
        for mod in chord.modifiers {
            guard let keyCode = Self.modifierKeyCode(mod) else { continue }
            let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: true)
            down?.post(tap: .cghidEventTap)
            try? await Task.sleep(for: .milliseconds(20))
        }
        var ok = true
        if let main = chord.mainKeyCode {
            let flags = chord.modifiers.reduce(CGEventFlags()) { $0.union(Self.flags(for: $1)) }
            let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(main), keyDown: true)
            let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(main), keyDown: false)
            down?.flags = flags
            up?.flags = flags
            down?.post(tap: .cghidEventTap)
            try? await Task.sleep(for: .milliseconds(30))
            up?.post(tap: .cghidEventTap)
            ok = down != nil && up != nil
        }
        for mod in chord.modifiers.reversed() {
            guard let keyCode = Self.modifierKeyCode(mod) else { continue }
            let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: false)
            up?.post(tap: .cghidEventTap)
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
        // 先移动到位(点击事件自带坐标,但移动让 hover 状态正确)
        CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: position, mouseButton: mouseButton)?
            .post(tap: .cghidEventTap)
        try? await Task.sleep(for: .milliseconds(40))
        for (round, type) in (0..<max(1, clickCount)).flatMap { r in types.enumerated().map { (r, $0.element) } } {
            _ = round
            let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: position, mouseButton: mouseButton)
            event?.post(tap: .cghidEventTap)
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    public func moveMouse(x: Double, y: Double) async -> Bool {
        guard canPostEvents else { return false }
        CGEvent(
            mouseEventSource: CGEventSource(stateID: .hidSystemState),
            mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: x, y: y), mouseButton: .left
        )?.post(tap: .cghidEventTap)
        return true
    }

    public func scroll(dyLines: Double) async -> Bool {
        guard canPostEvents else { return false }
        // 离散滚轮;dy1 正=向上(Cocoa 惯例)
        let event = CGEvent(scrollWheelEvent2Source: CGEventSource(stateID: .hidSystemState), units: .line, wheelCount: 1, wheel1: Int32(dyLines), wheel2: 0, wheel3: 0)
        event?.post(tap: .cghidEventTap)
        return true
    }

    // MARK: type: 分支(单事件 unicode 直插)

    private static func typeChunk(_ text: String) async -> Bool {
        let source = CGEventSource(stateID: .hidSystemState)
        // UniChar(UInt16)数组:keyboardSetUnicodeString 要 UTF-16 码元
        let units = Array(text.utf16)
        for keyDown in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: keyDown)
            units.withUnsafeBufferPointer { buffer in
                event?.keyboardSetUnicodeString(
                    stringLength: buffer.count,
                    unicodeString: buffer.baseAddress)
            }
            event?.post(tap: .cghidEventTap)
            try? await Task.sleep(for: .milliseconds(8))
        }
        return true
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

// MARK: - 按键名解析

/// "cmd+q" / "enter" 解析;目录 = 常用键 + 字母数字 + F1-F12。
public enum KeyChord {
    public enum Modifier: String, CaseIterable, Sendable {
        case command = "cmd", control = "ctrl", option = "alt", shift, function = "fn"
    }

    public struct Parsed: Sendable, Equatable {
        public let modifiers: [Modifier]
        public let mainKeyCode: UInt8?  // nil = 纯修饰键序列(如裸 cmd)
        public let description: String
    }

    static let namedKeys: [String: UInt8] = [
        "enter": 0x24, "return": 0x24,
        "escape": 0x35, "esc": 0x35,
        "tab": 0x30,
        "delete": 0x33, "backspace": 0x33,
        "space": 0x31,
        "up": 0x7E, "down": 0x7D, "left": 0x7B, "right": 0x7C,
        "home": 0x73, "end": 0x77,
        "pageup": 0x74, "pagedown": 0x79,
        // F 键不连续:仅收常用的 F1-F5
        "f1": 0x7A, "f2": 0x78, "f3": 0x63, "f4": 0x76, "f5": 0x60,
    ]

    /// 字母键位(ANSI 虚拟键位不按字母序,按 QWERTY 物理布局;Events.h)
    static let letterKeys: [Character: UInt8] = [
        "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05,
        "z": 0x06, "x": 0x07, "c": 0x08, "v": 0x09, "b": 0x0B,
        "q": 0x0C, "w": 0x0D, "e": 0x0E, "r": 0x0F, "t": 0x10,
        "o": 0x1F, "u": 0x20, "i": 0x22, "p": 0x23,
        "l": 0x25, "j": 0x26, "k": 0x28,
        "n": 0x2D, "m": 0x2E,
    ]

    /// 数字键位(同样按物理布局)
    static let digitKeys: [Character: UInt8] = [
        "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15, "6": 0x16,
        "5": 0x17, "9": 0x19, "7": 0x1A, "8": 0x1C, "0": 0x1D,
    ]

    public static func parse(_ chord: String) -> Parsed? {
        let parts = chord.lowercased()
            .split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard !parts.isEmpty else { return nil }
        var modifiers: [Modifier] = []
        var main: UInt8?
        for (index, part) in parts.enumerated() {
            if let mod = Modifier(rawValue: part) {
                // 最后一段不允许是修饰键(裸修饰无意义,防误触)
                if index == parts.count - 1 && parts.count > 1 { return nil }
                modifiers.append(mod)
                continue
            }
            guard main == nil else { return nil }  // 只允许一个主键
            if let code = namedKeys[part] {
                main = code
            } else if part.count == 1, let ch = part.first, let code = letterKeys[ch] {
                main = code
            } else if part.count == 1, let ch = part.first, let code = digitKeys[ch] {
                main = code
            } else {
                return nil
            }
        }
        return Parsed(modifiers: modifiers, mainKeyCode: main, description: chord.lowercased())
    }
}
