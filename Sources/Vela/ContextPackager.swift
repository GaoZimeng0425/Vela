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

    /// 主屏截图 → JPEG(ScreenCaptureKit)。
    /// **坐标契约**:图像像素 = 屏幕"点" 1:1(评审 F1:曾按 ≤1400 降采样,模型输出的
    /// 图像坐标被直接当点坐标用,1512 点屏右下角系统性偏 ~114 点)。分辨率不缩,
    /// 体积靠 JPEG 质量 0.35 压;模型输出的 (x,y) 可直接喂给 click。
    private static func screenshotJPEG() async -> Data? {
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
            return nil  // 无录屏权限/系统拒绝:降级纯文本上下文
        }
    }
}
