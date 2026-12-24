import AppKit
import StatusSurface
import SwiftUI

/// 一扇任务小窗的高度跟着内容走,到上限为止;上沿不动。用户自己拉过大小的照他的,不再改。
/// 这扇里点开、收起一步引起的,与内容同一条曲线、同样长短地变;新来的步骤直接到位。
/// 高度自己一拍一拍地改,不用窗口的 `animator()`:系统把那种也当成拉伸,照样发「在拉大小」的通知,就分不出是不是用户拉的了
@MainActor
final class FloatingWindowFit {
    /// 这扇窗口里的开合(注入到它的视图里);别的窗口的不算
    let folding = DisclosureMotion()
    private weak var window: NSWindow?
    private let limit: CGFloat
    /// 用户拉过大小
    private var isHandSized = false
    /// 正在往多高变、变的那一趟;没有在变为 nil
    private var moving: (target: CGFloat, run: Task<Void, Never>)?

    init(window: NSWindow, limit: CGFloat) {
        self.window = window
        self.limit = limit
    }

    isolated deinit { moving?.run.cancel() }

    /// 刚好装下内容要这么高(内容一开始开合就报来最后的高)
    func fit(to height: CGFloat) {
        guard let window, !isHandSized, !window.inLiveResize else { return }
        let fitted = min(height.rounded(.up), limit)
        guard fitted != moving?.target ?? window.frame.height else { return }
        moving?.run.cancel()
        moving = folding.isMoving ? (fitted, glide(window, to: fitted)) : nil
        if moving == nil {
            Self.setHeight(fitted, of: window)
            window.invalidateShadow() // 透明窗口的阴影照画出来的轮廓算,大小变了要重算
        }
    }

    /// 用户在拉大小:正变到一半的停在手上这个高,往后照他的
    func userResized() {
        isHandSized = true
        moving?.run.cancel()
        moving = nil
    }

    /// 与 `DesignTokens.Motion.stateChange` 同一条曲线。时长一到就停
    private func glide(_ window: NSWindow, to height: CGFloat) -> Task<Void, Never> {
        let start = ContinuousClock.now, from = window.frame.height
        return Task { [weak self, weak window] in
            var progress = 0.0
            while progress < 1, !Task.isCancelled, let window {
                progress = min(1, (.now - start) / .seconds(DesignTokens.Motion.stateChangeDuration))
                Self.setHeight((from + (height - from) * UnitCurve.easeInOut.value(at: progress)).rounded(), of: window)
                try? await Task.sleep(for: .milliseconds(8))
            }
            guard !Task.isCancelled else { return }
            window?.invalidateShadow()
            self?.moving = nil
        }
    }

    private static func setHeight(_ height: CGFloat, of window: NSWindow) {
        window.setFrame(TaskPanelLayout.fitted(window.frame, height: height, visible: window.screen?.visibleFrame), display: true)
    }
}
