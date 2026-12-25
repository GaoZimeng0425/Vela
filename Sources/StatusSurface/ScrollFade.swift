import SwiftUI

/// 滚动区的边缘(DESIGN.md「滚动区的边缘」):放不下时,还有内容没露出来的那一边用遮罩渐隐,不硬切。
/// 变淡的是内容自己,不盖玻璃、材质或颜色。滚到头的那一边完整显示,放得下时两边都没有。
///
/// 用法:直接套在 ScrollView 上,`.scrollFade()`(上下)、`.scrollFade(.horizontal)`、`.scrollFade(.bottom)`;
/// 底、边框、圆角裁切写在它后面,才不跟着变淡。程序要滚到某一项时,那一项加 `scrollFadeTarget(id)`,
/// `proxy.scrollTo(ScrollFadeTarget(id))`,停下时不落在渐隐里。
public struct ScrollFade: ViewModifier {
    /// 渐隐最长多少。全应用一个值,与条底下的过渡伸出的那一截(BarFade.tail)同一档
    public static let length = DesignTokens.Spacing.xxl

    let edges: Edge.Set
    @State private var amounts = ScrollFadeAmounts()

    public func body(content: Content) -> some View {
        content
            // 量截在 [0, 长度] 里,滚在中间时值不变,不触发重算
            .onScrollGeometryChange(for: ScrollFadeAmounts.self) { ScrollFadeAmounts($0, length: Self.length) } action: { _, new in
                amounts = new
            }
            .mask {
                ScrollFadeMask(amounts: amounts.only(edges))
                    // 不渐隐的边:内容铺进安全区(标题栏底下)的那一截不能被遮罩裁掉。要渐隐的边反过来,按视图排版的范围画:
                    // 挨着标题栏的滚动视图会自己往外多伸一截(被外壳裁掉),遮罩跟着伸出去,渐隐就落在看不见的地方
                    .ignoresSafeArea(edges: Edge.Set.all.subtracting(edges))
            }
    }
}

public extension View {
    /// 哪一边还有没露出来的内容,哪一边渐隐;只管 `edges` 里的边
    func scrollFade(_ edges: Edge.Set = .vertical) -> some View {
        modifier(ScrollFade(edges: edges))
    }

    /// 给程序滚动当靶子:比这一项上下各大出一个渐隐的长度,滚到它看得见时,这一项正好在渐隐之外
    func scrollFadeTarget(_ id: some Hashable) -> some View {
        background {
            Color.clear.id(ScrollFadeTarget(id)).padding(.vertical, -ScrollFade.length).allowsHitTesting(false)
        }
    }
}

/// `scrollFadeTarget` 记下的那块地方的名字
public struct ScrollFadeTarget<ID: Hashable>: Hashable {
    let id: ID

    public init(_ id: ID) {
        self.id = id
    }
}

/// 四条边各渐隐多长(0 = 不渐隐)
public struct ScrollFadeAmounts: Equatable, Sendable {
    public var top: CGFloat = 0
    public var bottom: CGFloat = 0
    public var leading: CGFloat = 0
    public var trailing: CGFloat = 0

    public init(top: CGFloat = 0, bottom: CGFloat = 0, leading: CGFloat = 0, trailing: CGFloat = 0) {
        self.top = top
        self.bottom = bottom
        self.leading = leading
        self.trailing = trailing
    }

    /// 由滚动的位置算:那一边外面还有多少没露出来,就渐隐多长,最多 `length`,地方太矮时最多占三分之一。
    /// `container` 是扣掉内缩后看得清的那一块(ScrollGeometry.containerSize 就是,实测):
    /// `offset` 从 `-insets.top` 走到 `content - container - insets.top`,所以下边不看 `insets.bottom`,右边同理
    public init(offset: CGPoint, content: CGSize, container: CGSize, insets: EdgeInsets, length: CGFloat) {
        func amount(_ hidden: CGFloat, within visible: CGFloat) -> CGFloat {
            max(0, min(hidden, length, visible / 3)).rounded()
        }
        top = amount(offset.y + insets.top, within: container.height)
        bottom = amount(content.height - offset.y - container.height - insets.top, within: container.height)
        leading = amount(offset.x + insets.leading, within: container.width)
        trailing = amount(content.width - offset.x - container.width - insets.leading, within: container.width)
    }

    init(_ geometry: ScrollGeometry, length: CGFloat) {
        self.init(offset: geometry.contentOffset, content: geometry.contentSize, container: geometry.containerSize,
                  insets: geometry.contentInsets, length: length)
    }

    /// 只留 `edges` 里的边
    func only(_ edges: Edge.Set) -> ScrollFadeAmounts {
        ScrollFadeAmounts(top: edges.contains(.top) ? top : 0, bottom: edges.contains(.bottom) ? bottom : 0,
                          leading: edges.contains(.leading) ? leading : 0, trailing: edges.contains(.trailing) ? trailing : 0)
    }
}

/// 遮罩:中间不透明,要渐隐的边从 0 长到 1。两个方向各一层,叠起来用
private struct ScrollFadeMask: View {
    let amounts: ScrollFadeAmounts

    var body: some View {
        VStack(spacing: 0) {
            ramp(from: .top, to: .bottom).frame(height: amounts.top)
            Color.black
            ramp(from: .bottom, to: .top).frame(height: amounts.bottom)
        }
        .mask {
            HStack(spacing: 0) {
                ramp(from: .leading, to: .trailing).frame(width: amounts.leading)
                Color.black
                ramp(from: .trailing, to: .leading).frame(width: amounts.trailing)
            }
        }
    }

    private func ramp(from start: UnitPoint, to end: UnitPoint) -> LinearGradient {
        LinearGradient(colors: [.clear, .black], startPoint: start, endPoint: end)
    }
}
