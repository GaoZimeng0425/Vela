import AppKit
@preconcurrency import ApplicationServices
import Foundation

/// AXElementing 的真机薄适配:每个方法就是一组 AXUIElement C 调用,无逻辑。
/// 迁移自 NemoNoise TextInjector(含 1s 消息超时 —— 默认 6s 会在 Electron/Chrome
/// 响应慢时冻住注入)。
internal final class RealAXElement: AXElementing {
    private let element: AXUIElement

    init(element: AXUIElement) {
        self.element = element
    }

    func valueText() -> String? {
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &ref)
        guard status == .success else { return nil }
        return ref as? String
    }

    func selectedText() -> String? {
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &ref)
        guard status == .success else { return nil }
        return ref as? String
    }

    @discardableResult
    func setSelectedText(_ text: String) -> Bool {
        AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString) == .success
    }

    @discardableResult
    func setValueText(_ text: String) -> Bool {
        AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, text as CFString) == .success
    }

    @discardableResult
    func setSelectedTextRange(_ range: NSRange) -> Bool {
        var cfRange = CFRange(location: range.location, length: range.length)
        guard let axValue = AXValueCreate(.cfRange, &cfRange) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, axValue) == .success
    }

    func subroleText() -> String? {
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &ref)
        guard status == .success else { return nil }
        return ref as? String
    }

    @discardableResult
    func press() -> Bool {
        AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    }
}

/// AXSystemProviding 的真机适配:systemWide 直取焦点元素(NemoNoise 同款单跳)、
/// NSWorkspace 前台 app 信息(含 Electron/CEF 框架探测)、激活等待。
internal final class RealAXSystem: AXSystemProviding {
    func focusedElement() -> AXElementBox? {
        let systemWide = AXUIElementCreateSystemWide()
        // AX 消息超时 1s(NemoNoise:默认 6s 会在 Electron/Chrome 慢响应时冻住注入)
        AXUIElementSetMessagingTimeout(systemWide, 1.0)
        var focused: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focused)
        guard status == .success, let ref = focused, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        // swiftlint:disable:next force_cast - 上面的 guard 核过 CFGetTypeID
        let axElement = ref as! AXUIElement
        AXUIElementSetMessagingTimeout(axElement, 1.0)
        return AXElementBox(RealAXElement(element: axElement))
    }

    func frontmostAppInfo() -> AXAppInfo? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return AXAppInfo(
            pid: app.processIdentifier,
            bundleID: app.bundleIdentifier,
            chromiumFramework: Self.hasChromiumFramework(app)
        )
    }

    func activateAndWaitFrontmost(pid: pid_t) async -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        app.activate(options: [.activateIgnoringOtherApps])
        let deadline = Date().addingTimeInterval(0.3)
        while Date() < deadline {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                return true
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    /// Electron/CEF 框架探测(NemoNoise 同款):标准 electron-builder 输出在
    /// Contents/Frameworks 下;未列名的 Electron app 也会被抓住。
    private static func hasChromiumFramework(_ app: NSRunningApplication) -> Bool {
        guard let bundleURL = app.bundleURL else { return false }
        let frameworks = bundleURL.appendingPathComponent("Contents/Frameworks", isDirectory: true)
        let fm = FileManager.default
        let electron = frameworks.appendingPathComponent("Electron Framework.framework", isDirectory: true)
        if fm.fileExists(atPath: electron.path) { return true }
        // CEF(Spotify 旧版 / Adobe 系)同一 Chromium AX 桥 → 同样假成功
        let cef = frameworks.appendingPathComponent("Chromium Embedded Framework.framework", isDirectory: true)
        return fm.fileExists(atPath: cef.path)
    }
}
