import StatusSurface
import SwiftUI

/// 骨架屏(DESIGN.md「骨架屏」):内容还在取时,先摆出它大概的样子,一道亮从左扫到右。
/// 取到了换成内容;确实一条都没有才换空白页(`EmptyStateCard`)或那一行说明。
/// `shapes` 只给形状,不上色:底色与扫过去的亮都在这里画
struct Skeleton<Shapes: View>: View {
    /// 读屏念的一句,如「正在取对话」
    let label: String
    @ViewBuilder let shapes: () -> Shapes
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isShown = false

    var body: some View {
        stack
            .foregroundStyle(SurfaceColors.fillHover)
            .overlay {
                if isShown, !reduceMotion { SweepLight(color: SurfaceColors.fillActive).mask { stack } }
            }
            .opacity(isShown ? 1 : 0)
            .stateChangeAnimation(value: isShown)
            .task {
                try? await Task.sleep(for: SkeletonMetrics.delay)
                if !Task.isCancelled { isShown = true }
            }
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
    }

    /// 收成一个视图:给的是好几条时,亮也是横着扫过整片,不是各扫各的
    private var stack: some View {
        VStack(alignment: .leading, spacing: 0) { shapes() }
    }
}

enum SkeletonMetrics {
    /// 等这么久还没取到才出:一下就好的不闪一下
    static let delay: Duration = .milliseconds(200)
    /// 一条代替一行字:条本身的高,与正文一行占的高
    static let barHeight: CGFloat = 10
    static let lineHeight: CGFloat = 16
}

/// 代替一行字的一条。不给宽就占满
struct SkeletonLine: View {
    var width: CGFloat?

    var body: some View {
        RoundedRectangle(cornerRadius: DesignTokens.Radius.xs, style: .continuous)
            .frame(width: width, height: SkeletonMetrics.barHeight)
            .frame(height: SkeletonMetrics.lineHeight)
    }
}

/// 代替一段字的几条。`trailing` 是每条右边空出多少:参差一点才像字
struct SkeletonLines: View {
    let trailing: [CGFloat]

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            ForEach(Array(trailing.enumerated()), id: \.offset) { SkeletonLine().padding(.trailing, $0.element) }
        }
    }
}

/// 对话还没接回来:两轮的样子,靠右一个气泡、下面几行回复;窗口矮、放不下两轮就只摆一轮
struct ChatSkeleton: View {
    var body: some View {
        ViewThatFits(in: .vertical) {
            turns(2)
            turns(1)
        }
    }

    private func turns(_ count: Int) -> some View {
        Skeleton(label: "正在取对话") {
            VStack(spacing: DesignTokens.Spacing.xxl) {
                ForEach(0..<count, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                        .frame(width: 180, height: 36)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    SkeletonLines(trailing: [0, 24, 140])
                }
            }
        }
    }
}

/// 任务还没读完:几张收着的任务卡
struct TaskCardsSkeleton: View {
    let count: Int

    var body: some View {
        Skeleton(label: "正在取任务") {
            VStack(spacing: DesignTokens.Spacing.sm) {
                ForEach(0..<count, id: \.self) { _ in
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous).frame(height: 56)
                }
            }
        }
    }
}
