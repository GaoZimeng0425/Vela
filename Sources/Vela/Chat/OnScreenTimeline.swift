import AppKit
import SwiftUI

/// 循环动画的节拍(「进行中」的三个点、在跑那一步的扫光):每隔 `interval` 重画一次;窗口不在屏上就停,回来接着走。
/// 不要换回 `TimelineView(.animation(minimumInterval:))`:窗口收起、被盖住后它照样每帧重排;在屏上时内容按间隔重画,
/// 排版却还是每帧一遍(2026-12-24 -O 量过:120 次/秒,进程 4–5% CPU;这样写是 30 次/秒,3% 上下)
struct OnScreenTimeline<Content: View>: View {
    let interval: TimeInterval
    @ViewBuilder let content: (Date) -> Content
    @State private var isOnScreen = false
    @State private var beat = Date()

    var body: some View {
        content(beat)
            .background(WindowVisibilityReader { isOnScreen = $0 }.accessibilityHidden(true))
            .task(id: isOnScreen) {
                // 由谁停:窗口看不见(id 变了)、视图撤下,这个任务就被取消
                while isOnScreen, !Task.isCancelled {
                    beat = Date()
                    // 醒在间隔的整数倍上:几处动画同一拍,停过再走也不错相位
                    let late = beat.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: interval)
                    try? await Task.sleep(for: .seconds(interval - late))
                }
            }
    }
}

/// 报告所在的窗口此刻看不看得见:窗口关掉、收起、被别的窗口完全盖住都算看不见(系统的「遮挡状态」管这三样)。
/// 循环动画据此停下——看不见的窗口里它照样每帧重排
struct WindowVisibilityReader: NSViewRepresentable {
    let onChange: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> WindowVisibilityView { WindowVisibilityView(onChange: onChange) }
    func updateNSView(_ view: WindowVisibilityView, context: Context) {}
}

final class WindowVisibilityView: NSView {
    private let onChange: @MainActor (Bool) -> Void

    init(onChange: @escaping @MainActor (Bool) -> Void) {
        self.onChange = onChange
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(report), name: NSWindow.didChangeOcclusionStateNotification,
                                                   object: window)
        }
        Task { @MainActor [weak self] in self?.report() } // 不在视图更新中改状态
    }

    @objc private func report() {
        onChange(window?.occlusionState.contains(.visible) == true)
    }
}
