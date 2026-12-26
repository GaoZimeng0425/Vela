import Observation
import StatusSurface
import SwiftUI

/// 刚发出的那句话的进场进度:只有那一行读 `progress`,每拍只重画它
@MainActor
@Observable
final class SentEntrance {
    private(set) var messageID: Int?
    private(set) var progress: CGFloat = 1

    func begin(_ id: Int) {
        progress = 0
        messageID = id
    }

    /// 同一句换了行号(临时行换成真的那一行):进场接着走
    func rename(from old: Int, to new: Int) {
        if messageID == old { messageID = new }
    }

    func advance(to value: CGFloat) {
        if messageID != nil { progress = value }
    }

    func finish() {
        if messageID != nil { messageID = nil }
        progress = 1
    }
}

/// 气泡进场:从输入卡片那一侧上来——淡入、从略小放大(锚在右下)、上移
struct SentEntranceEffect: ViewModifier {
    /// 进场开始时的大小
    static let startScale: CGFloat = 0.92

    let entrance: SentEntrance
    let messageID: Int

    func body(content: Content) -> some View {
        let progress = entrance.messageID == messageID ? entrance.progress : 1
        content
            .opacity(progress)
            .scaleEffect(Self.startScale + (1 - Self.startScale) * progress, anchor: .bottomTrailing)
            .offset(y: (1 - progress) * DesignTokens.Spacing.md)
    }
}
