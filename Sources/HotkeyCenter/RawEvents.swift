import Foundation

/// 与 CoreGraphics 解耦的中性原始事件(tap 收发层把 CGEvent 翻译成这个再喂给 HotkeyEngine)。
/// 只含值语义字段 → 纯逻辑层可以在单测里注入合成序列(spec §4.2 验收)。
/// 位布局与 `CGEventFlags` 一致,tap 层直接 `RawEventFlags(rawValue:)` 转换。
public struct RawEventFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let alternate   = RawEventFlags(rawValue: 1 << 19) // kCGEventFlagMaskAlternate 0x80000
    public static let control     = RawEventFlags(rawValue: 1 << 18) // kCGEventFlagMaskControl 0x40000
    public static let shift       = RawEventFlags(rawValue: 1 << 17) // kCGEventFlagMaskShift
    public static let command     = RawEventFlags(rawValue: 1 << 20) // kCGEventFlagMaskCommand
    public static let secondaryFn = RawEventFlags(rawValue: 1 << 23) // kCGEventFlagMaskSecondaryFn
    public static let function    = RawEventFlags(rawValue: 1 << 25) // kCGEventFlagMaskFunction
}

/// 事件来自哪条通道。fn 会同时出现在 flagsChanged(keycode 63)与
/// keyDown(0xB3 = 179;部分机型 0xA0 = 160)两条通道上,是双路去重的对象。
public enum RawEventChannel: Sendable, Hashable {
    case keyDown
    case keyUp
    case flagsChanged
    /// 时钟 tick:不是键盘事件,只表达「时间走到了 timestampMs」。
    /// 引擎保持无时钟依赖,确认式按下的截止由收发层按 `HotkeyEngine.nextDeadlineMs` 喂进来。
    case tick
}

public struct RawKeyEvent: Sendable, Hashable {
    public var channel: RawEventChannel
    /// HID keycode:63 = fn(flagsChanged 通道)、0xB3(=179)/0xA0(=160)= fn(keyDown 通道)、49 = space。
    public var keyCode: UInt32
    /// keyDown 通道恒 true,keyUp 通道恒 false;flagsChanged 通道 = 对应修饰位现在是按下还是松开。
    public var pressed: Bool
    /// 该事件携带的完整修饰键状态(三种通道都会带)。
    public var flags: RawEventFlags
    /// CGEvent autorepeat 位。按键按住不放的重复事件,engine 一律丢弃。
    public var isRepeat: Bool
    /// 事件时间戳,毫秒。engine 只做差值,任何单调时钟都行(单测注入合成值)。
    public var timestampMs: UInt64
    /// 发出该事件的进程 pid;等于 ownPID 时被防自环过滤(ADR-0006:吞掉自己注入的事件)。
    public var senderPID: Int32

    public init(
        channel: RawEventChannel,
        keyCode: UInt32,
        pressed: Bool,
        flags: RawEventFlags = [],
        isRepeat: Bool = false,
        timestampMs: UInt64,
        senderPID: Int32 = 0
    ) {
        self.channel = channel
        self.keyCode = keyCode
        self.pressed = pressed
        self.flags = flags
        self.isRepeat = isRepeat
        self.timestampMs = timestampMs
        self.senderPID = senderPID
    }
}

extension RawKeyEvent {
    /// 时钟 tick(时间戳须与键盘事件同一时钟:CLOCK_UPTIME_RAW 毫秒,实测与 CGEvent.timestamp 一致)。
    public static func tick(at timestampMs: UInt64) -> RawKeyEvent {
        RawKeyEvent(channel: .tick, keyCode: 0, pressed: false, timestampMs: timestampMs)
    }
}

/// 关键 keycode 集中定义(避免魔数散落)。
public enum HotkeyCodes {
    /// space(⌘⌥Space 免提切换)。
    public static let space: UInt32 = 49
    /// fn — flagsChanged 通道。
    public static let fnFlags: UInt32 = 63
    /// fn — keyDown/keyUp 通道(机型差异:0xB3 == 179,部分机型 0xA0 == 160)。
    /// 注:工单原文「0xB3 与 179」是同一个数;ADR-0006 背景里另有 0xA0,一并听上。
    public static let fnKeyEvents: Set<UInt32> = [0xB3, 0xA0]
    /// flagsChanged 通道上所有 fn 相关 keycode(engine 判定通道归属用)。
    public static let fnAll: Set<UInt32> = [fnFlags, 0xB3, 0xA0]
}
