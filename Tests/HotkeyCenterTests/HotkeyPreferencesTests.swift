import Foundation
import Testing
import TestTempRoot
@testable import HotkeyCenter

/// 确认阈值的设置存储(工单 17 / 18):每个用例一个独立的 UserDefaults 套件,不碰真实设置,用完即删。
final class HotkeyPreferencesTests {
    private let suiteName = TestTempRoot.suiteName("hotkeys")
    private let defaults: UserDefaults
    private let prefs: HotkeyPreferences

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suiteName))
        prefs = HotkeyPreferences(defaults: defaults)
    }

    deinit {
        defaults.removePersistentDomain(forName: suiteName)
    }

    @Test("未设置 → 150ms,引擎配置同值")
    func unsetFallsBackToDefault() {
        #expect(prefs.holdThresholdMs == 150)
        #expect(prefs.engineConfig().holdThresholdMs == 150)
    }

    @Test("保存后读回;超出 0…600 夹到边界")
    func saveClampsIntoRange() {
        prefs.setHoldThresholdMs(0)
        #expect(prefs.holdThresholdMs == 0)
        prefs.setHoldThresholdMs(1_000)
        #expect(prefs.holdThresholdMs == 600)
        prefs.setHoldThresholdMs(-5)
        #expect(prefs.holdThresholdMs == 0)
        #expect(prefs.engineConfig().holdThresholdMs == 0)
    }

    @Test("存储被手改成范围外或非整数 → 回到 150ms")
    func invalidStoredValueFallsBack() {
        defaults.set(-5, forKey: HotkeyPreferences.holdThresholdKey)
        #expect(prefs.holdThresholdMs == 150)
        defaults.set("abc", forKey: HotkeyPreferences.holdThresholdKey)
        #expect(prefs.holdThresholdMs == 150)
    }
}
