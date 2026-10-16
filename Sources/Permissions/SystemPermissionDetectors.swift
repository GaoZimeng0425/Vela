import AVFoundation
import CoreGraphics
import Foundation
@preconcurrency import ApplicationServices

extension PermissionDetectors {

    /// 真系统检测(spec §4.14 / 工单 I1):
    /// - 录屏:CGPreflightScreenCaptureAccess / CGRequestScreenCaptureAccess;
    /// - 设备控制(旧「辅助功能」,ADR-0007 权限面):AXIsProcessTrusted(WithOptions);
    /// - 麦克风:AVCaptureDevice.authorizationStatus / requestAccess(for: .audio);
    /// - 🌐键:无系统 API 可查 → 恒 needsManualCheck(ADR-0006)。
    ///
    /// Bool 型 API(CGPreflight / AXIsProcessTrusted)区分不了「没问过」与「拒绝过」:
    /// preflight 未授权一律报 undetermined;request 走完弹窗仍拿不到 → denied
    /// (此时系统以后也不会再弹,只能手动开——TCC 实测教训,票 06/10)。
    public static func system() -> PermissionDetectors {
        PermissionDetectors(
            screenRecording: { mode in
                if CGPreflightScreenCaptureAccess() { return .ok }
                guard mode == .request else { return .undetermined }
                _ = CGRequestScreenCaptureAccess()
                return CGPreflightScreenCaptureAccess() ? .ok : .denied
            },
            deviceControl: { mode in
                if AXIsProcessTrusted() { return .ok }
                guard mode == .request else { return .undetermined }
                let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                return AXIsProcessTrustedWithOptions(options) ? .ok : .denied
            },
            microphone: { mode in
                switch AVCaptureDevice.authorizationStatus(for: .audio) {
                case .authorized:
                    return .ok
                case .notDetermined:
                    guard mode == .request else { return .undetermined }
                    _ = await AVCaptureDevice.requestAccess(for: .audio)
                    return AVCaptureDevice.authorizationStatus(for: .audio) == .authorized ? .ok : .denied
                case .denied, .restricted:
                    return .denied
                @unknown default:
                    return .undetermined
                }
            },
            globeKeyHint: { _ in .needsManualCheck }
        )
    }
}
