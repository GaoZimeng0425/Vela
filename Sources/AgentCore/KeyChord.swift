import Foundation

// MARK: - 按键名解析

/// "cmd+q" / "enter" 解析;目录 = 常用键 + 字母数字 + F1-F5。
/// 住在 AgentCore:press_key 发事件与门控判定共用同一个解析器(各自理解按键 = 绕过门控,评审 C1)。
public enum KeyChord {
    public enum Modifier: String, CaseIterable, Sendable {
        case command = "cmd", control = "ctrl", option = "alt", shift, function = "fn"
    }

    public struct Parsed: Sendable, Equatable {
        public let modifiers: [Modifier]
        public let mainKeyCode: UInt8?  // nil = 纯修饰键序列(如裸 cmd)
        public let description: String
    }

    public static let namedKeys: [String: UInt8] = [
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
    public static let letterKeys: [Character: UInt8] = [
        "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05,
        "z": 0x06, "x": 0x07, "c": 0x08, "v": 0x09, "b": 0x0B,
        "q": 0x0C, "w": 0x0D, "e": 0x0E, "r": 0x0F, "t": 0x10,
        "o": 0x1F, "u": 0x20, "i": 0x22, "p": 0x23,
        "l": 0x25, "j": 0x26, "k": 0x28,
        "n": 0x2D, "m": 0x2E,
    ]

    /// 数字键位(同样按物理布局)
    public static let digitKeys: [Character: UInt8] = [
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
