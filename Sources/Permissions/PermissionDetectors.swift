import Foundation

/// 单项权限检测器:输入模式,输出该权限当前状态。
/// 闭包可注入——单测用假实现(状态判定矩阵),生产用 `.system()`(真 CG/AX/AVCaptureDevice API)。
public struct PermissionDetectors: Sendable {

    public enum Mode: Sendable, Equatable {
        /// 只读检测,绝不触发系统弹窗(巡检 / 菜单红点用)。
        case preflight
        /// 主动请求:必要时弹系统授权框(首启引导「去授权」按钮用)。
        case request
    }

    public typealias Detector = @Sendable (Mode) async -> PermissionState

    public let screenRecording: Detector
    public let deviceControl: Detector
    public let microphone: Detector
    public let globeKeyHint: Detector

    public init(
        screenRecording: @escaping Detector,
        deviceControl: @escaping Detector,
        microphone: @escaping Detector,
        globeKeyHint: @escaping Detector
    ) {
        self.screenRecording = screenRecording
        self.deviceControl = deviceControl
        self.microphone = microphone
        self.globeKeyHint = globeKeyHint
    }

    public func detector(for item: PermissionItem) -> Detector {
        switch item {
        case .screenRecording: screenRecording
        case .deviceControl: deviceControl
        case .microphone: microphone
        case .globeKeyHint: globeKeyHint
        }
    }

    /// 全部项恒同一状态(测试/预览用)。
    public static func uniform(_ state: PermissionState) -> PermissionDetectors {
        constant { _ in state }
    }

    /// 按项脚本化状态(测试/预览用)。
    public static func constant(_ resolve: @escaping @Sendable (PermissionItem) -> PermissionState) -> PermissionDetectors {
        self.init(
            screenRecording: { _ in resolve(.screenRecording) },
            deviceControl: { _ in resolve(.deviceControl) },
            microphone: { _ in resolve(.microphone) },
            globeKeyHint: { _ in resolve(.globeKeyHint) }
        )
    }
}
