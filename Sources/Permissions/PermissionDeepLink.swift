import Foundation

/// 系统设置直达锚点(spec §4.14:点按钮直达对应面板)。
/// 前三个为「隐私与安全」各分面板;🌐键在「键盘」面板(ADR-0006 吞 fn 依赖该设置)。
public enum PermissionDeepLink {

    public static func anchor(for item: PermissionItem) -> String {
        switch item {
        case .screenRecording:
            return "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        case .deviceControl:
            // macOS 27 该面板已改名「设备控制和数据访问」,旧 Privacy_Accessibility 锚点仍路由到位。
            return "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        case .microphone:
            return "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        case .globeKeyHint:
            return "x-apple.systempreferences:com.apple.Keyboard-Settings.extension"
        }
    }

    public static func url(for item: PermissionItem) -> URL? {
        URL(string: anchor(for: item))
    }
}
