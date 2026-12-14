import AppKit
@preconcurrency import ApplicationServices
import Foundation
import ScreenCaptureKit

/// 真实现:NSWorkspace 前台信息 + AX 窗口标题 + ScreenCaptureKit 整屏截图(不含 Vela 自己的窗口)。
/// 截图**不降采样**(图像像素=屏幕点 1:1,坐标契约见 ContextPack);体积靠 JPEG 质量压。
@MainActor
public struct ScreenCaptureKitCapturer: ScreenContextCapturing {
    /// 前台来源(工单 22):装配层注入 FrontmostTracker——前台是 Vela 自身时回退最近他应用
    private let frontmost: @Sendable () -> FrontmostApp?

    public init(frontmost: (@Sendable () -> FrontmostApp?)? = nil) {
        self.frontmost = frontmost ?? FrontmostApp.liveSource
    }

    public func capture() async -> ContextPack {
        let app = frontmost()
        // 护栏独立于来源:前台是自身时连窗口标题的 AX 读也不发(工单 22)
        let title: String
        if let app, !app.isSelf {
            title = AXSnapshotter.copyElement(AXUIElementCreateApplication(app.pid), kAXFocusedWindowAttribute)
                .map { AXSnapshotter.copyString($0, kAXTitleAttribute) } ?? ""
        } else {
            title = ""
        }
        let shot = await screenshotJPEG()
        return ContextPack(
            frontmostApp: app?.localizedName ?? "(未知)",
            frontmostBundleID: app?.bundleID ?? "",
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
            // 排除 Vela 自己(对话窗口、状态浮窗):对话窗口留在前面时截到的仍是底下要操作的应用
            let ownPID = ProcessInfo.processInfo.processIdentifier
            let own = content.applications.filter { $0.processID == ownPID }
            let filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
            let config = SCStreamConfiguration()
            config.width = Int(display.frame.width)   // 点分辨率,不降采样
            config.height = Int(display.frame.height)
            config.showsCursor = true
            config.capturesAudio = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            // 票 C1:锁屏/显示器切换瞬间的整幅同色假帧按采集失败处理,不喂给视觉模型
            guard !FrameVitality.isUniformFrame(image) else { return nil }
            let rep = NSBitmapImageRep(cgImage: image)
            return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.35])
        } catch {
            return nil
        }
    }
}
