import AppKit
import SwiftUI

/// 用户把状态浮窗拖到了哪:卡四周的余地里,左边、下边各占多少(0…1)。
/// 记比例不记坐标:卡变高变宽、换一块大小不同的屏,靠边的还靠边、居中的还居中,整张卡总在屏里。
struct PanelPlace: Equatable {
    /// 卡离屏幕可用区域的边最近多少
    static let edgeMargin = DesignTokens.Spacing.md

    let x: CGFloat
    let y: CGFloat

    init(x: CGFloat, y: CGFloat) {
        self.x = min(max(x, 0), 1)
        self.y = min(max(y, 0), 1)
    }

    /// 卡被拖到了 `card`:出了屏的按贴着边算
    init(card: NSRect, in screen: NSRect) {
        let area = screen.insetBy(dx: Self.edgeMargin, dy: Self.edgeMargin)
        func share(_ offset: CGFloat, of room: CGFloat) -> CGFloat { room > 0 ? offset / room : 0.5 }
        self.init(x: share(card.minX - area.minX, of: area.width - card.width),
                  y: share(card.minY - area.minY, of: area.height - card.height))
    }

    /// 这么大的卡摆在 `screen` 的哪儿(左下角)。比屏还高的露出下边:按钮在那儿
    func origin(of card: CGSize, in screen: NSRect) -> NSPoint {
        let area = screen.insetBy(dx: Self.edgeMargin, dy: Self.edgeMargin)
        // 取整点:窗口的位置会被舍到整点,比例乘回来差一丝就少 1
        return NSPoint(x: (area.minX + x * max(0, area.width - card.width)).rounded(),
                       y: (area.minY + y * max(0, area.height - card.height)).rounded())
    }
}

/// 拖到的位置存在哪;nil = 没拖过,在底部中间
@MainActor
struct PanelPlaceStore {
    var load: @MainActor () -> PanelPlace? = { nil }
    var save: @MainActor (PanelPlace?) -> Void = { _ in }

    static func defaults(_ defaults: UserDefaults, key: String = "statusPanelPlace") -> PanelPlaceStore {
        PanelPlaceStore(
            load: {
                guard let saved = defaults.array(forKey: key) as? [Double], saved.count == 2,
                      saved.allSatisfy(\.isFinite) else { return nil }
                return PanelPlace(x: saved[0], y: saved[1])
            },
            save: { place in
                guard let place else { return defaults.removeObject(forKey: key) }
                defaults.set([Double(place.x), Double(place.y)], forKey: key)
            })
    }
}

// MARK: - 拖拽图标

enum PanelGripEvent {
    case pressed, moved, released, doubleClicked
}

/// 浮窗上的拖拽图标:按住拖动整张卡,双击回到底部中间
struct PanelGrip: View {
    let model: CaptionModel
    /// 一行的小条上平时不画,指针移到卡上才出现
    var onlyOnHover = false

    private var isShown: Bool { !onlyOnHover || model.isPointerOverCard }

    var body: some View {
        Image(systemName: "line.3.horizontal")
            .font(DesignTokens.Typography.iconSm)
            .modifier(HoverBrightenedText())
            .frame(width: 22, height: 21, alignment: onlyOnHover ? .center : .trailing) // 高同徽标,卡头不因它变高
            .overlay { GripCatcher(onEvent: { model.onGrip($0) }) }
            .background {
                GeometryReader { geo in
                    let frame = geo.frame(in: .named(CaptionSurfaceView.rootSpace))
                    Color.clear
                        .onAppear { model.gripFrame = frame }
                        .onChange(of: frame) { _, new in model.gripFrame = new }
                }
            }
            .opacity(isShown ? 1 : 0)
            .microInteractionAnimation(value: isShown)
            .accessibilityElement()
            .accessibilityLabel("拖动浮窗")
            .accessibilityAction(named: "回到底部中间") { model.onGrip(.doubleClicked) }
    }
}

/// 接鼠标的那一层。不用 SwiftUI 的拖动手势:窗口跟着指针走,指针在窗口里的位置不变,手势收不到后面的移动
private struct GripCatcher: NSViewRepresentable {
    let onEvent: @MainActor (PanelGripEvent) -> Void

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.toolTip = "按住拖动;双击回到底部中间"
        return view
    }

    func updateNSView(_ view: CatcherView, context: Context) { view.onEvent = onEvent }

    final class CatcherView: NSView {
        var onEvent: @MainActor (PanelGripEvent) -> Void = { _ in }

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { onEvent(event.clickCount == 2 ? .doubleClicked : .pressed) }
        override func mouseDragged(with event: NSEvent) { onEvent(.moved) }
        override func mouseUp(with event: NSEvent) { onEvent(.released) }
    }
}
