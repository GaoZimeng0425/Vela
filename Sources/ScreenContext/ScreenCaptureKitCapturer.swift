import AgentCore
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
        let shot = await screenshotJPEG(crop: nil)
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
        await screenshotJPEG(crop: nil)
    }

    /// 只截某个应用的窗口(look 在目标应用不在前台时用,被别的窗口挡住的也截得到):尺寸与坐标仍与整屏 1:1,
    /// 窗口之外是空白。它在主屏上没有在屏窗口时退回整屏(`appOnly` = false)
    public func screenshot(ofApp pid: pid_t) async -> AppScreenshot? {
        guard Self.mayCapture(app: pid) else { return nil }
        if let shot = await screenshotJPEG(crop: nil, only: pid) { return AppScreenshot(jpeg: shot, appOnly: true) }
        return await screenshot().map { AppScreenshot(jpeg: $0, appOnly: false) }
    }

    /// Vela 自己的窗口任何时候都不单独截
    nonisolated static func mayCapture(app pid: pid_t) -> Bool { !OwnProcess.owns(pid) }

    /// 只截一块(指点的截图工具用,ADR-0019 决策 4):与整屏同一条路——排除 Vela 自己的窗口、
    /// 点分辨率 1:1、JPEG 0.35。rect 是屏幕点(CG 全局坐标):取与它相交最大的那块屏、裁到相交部分,
    /// 跨两块屏时拿到的是它大部分所在的那块。没有相交的屏 = nil
    public func screenshot(in rect: CGRect) async -> Data? {
        await screenshotJPEG(crop: rect)
    }

    /// 主屏(优先 origin==zero)或给定范围截图 → JPEG;失败返回 nil(大脑降级纯文本)。
    private func screenshotJPEG(crop: CGRect?, only: pid_t? = nil) async -> Data? {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let display: SCDisplay
            if let crop {
                // 与范围相交最大的那块屏;完全不相交 = 范围不在任何屏上
                guard let picked = content.displays
                    .map({ ($0, $0.frame.intersection(crop)) })
                    .max(by: { $0.1.width * $0.1.height < $1.1.width * $1.1.height }),
                    picked.1.width > 0, picked.1.height > 0 else { return nil }
                display = picked.0
            } else {
                guard let primary = content.displays.first(where: { $0.frame.origin == .zero }) ?? content.displays.first else {
                    return nil
                }
                display = primary
            }
            guard let filter = Self.filter(content, display: display, only: only) else { return nil }
            let config = SCStreamConfiguration()
            config.width = Int(display.frame.width) // 点分辨率,不降采样
            config.height = Int(display.frame.height)
            config.showsCursor = only == nil
            config.capturesAudio = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            // 票 C1:锁屏/显示器切换瞬间的整幅同色假帧按采集失败处理,不喂给视觉模型;
            // 裁块不查——用户框住一块纯色的窗口是正常内容,不是假帧
            if crop == nil, FrameVitality.isUniformFrame(image) { return nil }
            let rep = NSBitmapImageRep(cgImage: Self.cropped(image: image, display: display.frame, crop: crop))
            return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.35])
        } catch {
            return nil
        }
    }

    /// 只截一个应用:它在这块屏上没有在屏普通窗口时 nil。否则整屏、排除 Vela 自己
    /// (对话窗口、状态浮窗、指点的覆盖窗与工具栏):对话窗口留在前面时截到的仍是底下要操作的应用
    private static func filter(_ content: SCShareableContent, display: SCDisplay, only: pid_t?) -> SCContentFilter? {
        if let only {
            let visible = content.windows.contains {
                $0.owningApplication?.processID == only && $0.windowLayer == 0 && $0.frame.intersects(display.frame)
            }
            let apps = content.applications.filter { $0.processID == only }
            guard visible, !apps.isEmpty else { return nil }
            return SCContentFilter(display: display, including: apps, exceptingWindows: [])
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let own = content.applications.filter { $0.processID == ownPID }
        return SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
    }

    /// 裁剪的像素范围:屏幕点 rect 与显示器相交的部分换到图像像素——图像 = 显示器点 1:1,
    /// 原点是显示器左上(与 CG 窗口坐标同向)。不相交 = nil。纯函数,测试直接打
    nonisolated static func cropRect(for crop: CGRect, in display: CGRect) -> CGRect? {
        let visible = display.intersection(crop)
        guard visible.width > 0, visible.height > 0 else { return nil }
        return CGRect(x: visible.minX - display.minX, y: visible.minY - display.minY,
                      width: visible.width, height: visible.height)
    }

    /// 整幅或裁到范围;兜底裁不出时给整幅(有图总比没图强)
    private static func cropped(image: CGImage, display: CGRect, crop: CGRect?) -> CGImage {
        guard let crop, let pixel = cropRect(for: crop, in: display) else { return image }
        return image.cropping(to: pixel) ?? image
    }
}
