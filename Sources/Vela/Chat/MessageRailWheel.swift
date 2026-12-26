import AppKit
import SwiftUI

// 指示条那一列要认鼠标悬停,盖住的那条竖带上滚轮事件就到了 SwiftUI 的外壳手里,它下面的消息列表收不到。
// 这里在列上盖一层只接滚轮的视图,原样转给列表

/// 只在派发滚轮事件时接事件;点击、悬停照旧穿过它落到指示条上
final class RailWheelView: NSView {
    /// 此刻派发的是不是滚轮事件(测试换掉:它不经应用的事件队列)
    static var isDispatchingWheel: @MainActor () -> Bool = { NSApp.currentEvent?.type == .scrollWheel }

    /// 滚轮交给谁:消息列表
    var target: () -> NSView? = { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { Self.isDispatchingWheel() ? super.hitTest(point) : nil }

    override func scrollWheel(with event: NSEvent) { target()?.scrollWheel(with: event) }
}

struct RailWheel: NSViewRepresentable {
    let glide: ScrollGlide

    func makeNSView(context: Context) -> RailWheelView {
        let view = RailWheelView()
        view.target = { [weak glide] in glide?.list }
        return view
    }

    func updateNSView(_: RailWheelView, context _: Context) {}
}
