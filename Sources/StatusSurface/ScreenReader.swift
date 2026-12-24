import AppKit

/// 让读屏念一句(苹果规范 voiceover.md › Navigation:界面上出现了新东西要告诉读屏)。只播报,不动焦点;VoiceOver 没开时系统不念
@MainActor
public enum ScreenReader {
    /// `priority`:默认打断正在念的——等人放行、出错都要马上知道;选中项这类跟着操作走的用 `.medium`
    public static func announce(_ text: String, priority: NSAccessibilityPriorityLevel = .high) {
        NSAccessibility.post(element: NSApp.keyWindow ?? NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: priority.rawValue])
    }
}
