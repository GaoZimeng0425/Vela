import StatusSurface
import SwiftUI

/// 思考强度的条(DESIGN.md「思考强度的条」;布局照 ZCode 的模型单子,2026-12-30 用户给了参考图,颜色仍是玻璃上的一层填充):
/// 一条中性的槽,从左头填到圆钮;圆钮是白的。档位各占一头与正中;拖动时圆钮跟手、越到哪一档当场换成那一档,松手吸附到最近的一档;
/// 点槽直接跳到那一档。换了档单子不收(收不收由外面的单子管)
struct EffortBar: View {
    let levels: [String]
    let current: String
    let set: (String) -> Void

    /// 槽高与圆钮的直径(DESIGN.md「思考强度的条」)
    enum Metrics {
        static let track: CGFloat = DesignTokens.Spacing.xxl
        /// 比槽高 4,压在槽上看得出是一粒
        static let thumb: CGFloat = 28
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 拖动中圆钮的位置(0...1,槽的两头是 0 与 1);没在拖是 nil
    @State private var dragging: Double?
    @State private var width: CGFloat = 0

    /// 第 `index` 档在槽上的位置:第一档在最左、最后一档在最右,中间均分
    static func position(of index: Int, count: Int) -> Double {
        count > 1 ? Double(index) / Double(count - 1) : 0
    }

    /// 位置 `p` 离哪一档最近
    static func nearest(to p: Double, count: Int) -> Int {
        guard count > 1 else { return 0 }
        return Int(min(max((p * Double(count - 1)).rounded(), 0), Double(count - 1)))
    }

    /// 手指落在 `x`(条自己的坐标)时对应的位置:圆钮整个走在槽里,所以两头各扣掉半个圆钮
    static func fraction(at x: CGFloat, width: CGFloat) -> Double {
        let travel = width - Metrics.thumb
        guard travel > 0 else { return 0 }
        return min(max(Double((x - Metrics.thumb / 2) / travel), 0), 1)
    }

    /// 圆钮现在显示在哪:拖动中跟手,平时在当前档上
    private var shown: Double {
        dragging ?? Self.position(of: levels.firstIndex(of: current) ?? 0, count: levels.count)
    }

    var body: some View {
        let travel = width - Metrics.thumb
        ZStack(alignment: .leading) {
            Capsule()
                .fill(SurfaceColors.fill)
                .frame(height: Metrics.track)
            // 从左头填到圆钮的正中:看得出走到哪儿了
            Capsule()
                .fill(SurfaceColors.fillActive)
                .frame(width: Metrics.thumb / 2 + shown * travel, height: Metrics.track)
            Circle()
                .fill(SurfaceColors.knob)
                .frame(width: Metrics.thumb, height: Metrics.thumb)
                .shadow(color: SurfaceColors.Glass.shadow, radius: 3, y: 1)
                .offset(x: shown * travel)
        }
        .frame(height: Metrics.thumb)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .onChanged { value in
                    let p = Self.fraction(at: value.location.x, width: width)
                    dragging = p
                    let nearest = levels[Self.nearest(to: p, count: levels.count)]
                    if nearest != current { set(nearest) }
                }
                .onEnded { _ in dragging = nil } // 一松手回到当前档上(吸附)
        )
        // 拖着的时候圆钮跟手不加动画;松手吸附、别处换了档,走状态切换那一档
        .animation(reduceMotion || dragging != nil ? nil : DesignTokens.Motion.stateChange, value: shown)
        .accessibilityElement(children: .ignore)
        // 名字里带上当前的档:Mac 上这类可调节的件念不出单独设的「值」(2026-12-30 测试里读屏树读到的是空),档名跟着名字走才听得出现在是哪一档
        .accessibilityLabel("思考强度,\(ComposerCommands.effortLabel(current))")
        .accessibilityValue(ComposerCommands.effortLabel(current))
        .accessibilityAdjustableAction { direction in
            let index = levels.firstIndex(of: current) ?? 0
            switch direction {
            case .increment: if index < levels.count - 1 { set(levels[index + 1]) }
            case .decrement: if index > 0 { set(levels[index - 1]) }
            @unknown default: break
            }
        }
    }
}
