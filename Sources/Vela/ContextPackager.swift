import AppKit
import ApplicationServices
import Brain
import Foundation
import ScreenCaptureKit

/// 上下文包采集(组装层;Session/Brain 不碰 AppKit)。
/// 整屏截图(ScreenCaptureKit)+ 前台应用名 + 前台窗口标题,全部 best-effort:
/// 任一步失败只降级该字段(截图失败 → 大脑纯文本决策),绝不抛错阻断会话。
enum ContextPackager {
    static func capture() async -> ContextPack {
        let frontmost = NSWorkspace.shared.frontmostApplication
        let title = frontmost.map { windowTitle(of: $0.processIdentifier) } ?? ""
        let shot = await screenshotJPEG()
        return ContextPack(
            frontmostApp: frontmost?.localizedName ?? "(未知)",
            frontmostBundleID: frontmost?.bundleIdentifier ?? "",
            windowTitle: title,
            screenshotJPEG: shot,
            capturedAt: Date().timeIntervalSince1970
        )
    }

    /// 前台窗口标题(AX 读 focusedWindow.title;失败返回空)。
    private static func windowTitle(of pid: pid_t) -> String {
        let app = AXUIElementCreateApplication(pid)
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let focused = window
        else { return "" }
        var title: CFTypeRef?
        AXUIElementCopyAttributeValue(focused as! AXUIElement, kAXTitleAttribute as CFString, &title)
        return title as? String ?? ""
    }

    /// 主屏截图 → JPEG(ScreenCaptureKit;长边 ≤1400、质量 0.4:视觉够用、payload 克制)。
    private static func screenshotJPEG() async -> Data? {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.frame.origin == .zero }) ?? content.displays.first else {
                return nil
            }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let config = SCStreamConfiguration()
            let long = max(display.frame.width, display.frame.height)
            let scale = min(1.0, 1400.0 / long)
            config.width = Int(display.frame.width * scale)
            config.height = Int(display.frame.height * scale)
            config.showsCursor = true
            config.capturesAudio = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let rep = NSBitmapImageRep(cgImage: image)
            return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.4])
        } catch {
            return nil  // 无录屏权限/系统拒绝:降级纯文本上下文
        }
    }
}
