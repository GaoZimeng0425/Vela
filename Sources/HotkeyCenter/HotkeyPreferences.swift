import Foundation

/// 按住手势的设置存储:确认阈值(组合键本身由 KeyboardShortcuts 存)。
public struct HotkeyPreferences {
    /// 毫秒;缺省 150,0 = 按下立即确认
    public static let holdThresholdKey = "vela.hotkeyHoldThresholdMs"
    public static let holdThresholdRange = 0...600
    public static let defaultHoldThresholdMs = 150

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// 存储缺省、非整数或超出范围 → 缺省值。
    public var holdThresholdMs: Int {
        guard let ms = defaults.object(forKey: Self.holdThresholdKey) as? Int,
              Self.holdThresholdRange.contains(ms)
        else { return Self.defaultHoldThresholdMs }
        return ms
    }

    /// 夹进 0…600 后保存。
    public func setHoldThresholdMs(_ ms: Int) {
        let clamped = min(max(ms, Self.holdThresholdRange.lowerBound), Self.holdThresholdRange.upperBound)
        defaults.set(clamped, forKey: Self.holdThresholdKey)
    }

    public func engineConfig() -> HotkeyEngine.Config {
        HotkeyEngine.Config(holdThresholdMs: UInt64(holdThresholdMs))
    }
}
