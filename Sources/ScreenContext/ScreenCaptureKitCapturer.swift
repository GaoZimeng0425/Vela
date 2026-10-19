import AppKit
@preconcurrency import ApplicationServices
import Foundation
import ScreenCaptureKit

/// 真实现:NSWorkspace 前台信息 + AX 窗口标题 + ScreenCaptureKit 整屏截图。
/// 截图**不降采样**(图像像素=屏幕点 1:1,坐标契约见 ContextPack);体积靠 JPEG 质量压。
@MainActor
public struct ScreenCaptureKitCapturer: ScreenContextCapturing {
    public init() {}

    public func capture() async -> ContextPack {
        let frontmost = NSWorkspace.shared.frontmostApplication
        let title = frontmost
            .flatMap { AXSnapshotter.copyElement(AXUIElementCreateApplication($0.processIdentifier), kAXFocusedWindowAttribute) }
            .map { AXSnapshotter.copyString($0, kAXTitleAttribute) } ?? ""
        let shot = await screenshotJPEG()
        return ContextPack(
            frontmostApp: frontmost?.localizedName ?? "(未知)",
            frontmostBundleID: frontmost?.bundleIdentifier ?? "",
            windowTitle: title,
            screenshotJPEG: shot,
            capturedAt: Date().timeIntervalSince1970
        )
    }

    /// 只截图(look 用):不碰 AX——前台应用卡死时也不会在主线程上挂住(评审 L1)。
    public func screenshot() async -> Data? {
        await screenshotJPEG()
    }

    /// 主屏(优先 origin==zero)截图 → JPEG;失败返回 nil(大脑降级纯文本)。
    private func screenshotJPEG() async -> Data? {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.frame.origin == .zero }) ?? content.displays.first else {
                return nil
            }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let config = SCStreamConfiguration()
            config.width = Int(display.frame.width)   // 点分辨率,不降采样
            config.height = Int(display.frame.height)
            config.showsCursor = true
            config.capturesAudio = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let rep = NSBitmapImageRep(cgImage: image)
            return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.35])
        } catch {
            return nil
        }
    }
}
