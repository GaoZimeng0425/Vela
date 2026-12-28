import AgentCore
import Session
import StatusSurface
import SwiftUI

/// 顶栏左边的上下文占用(docs/design/chat-window.md「顶栏」):容量条、「24K/1M」、缓存命中率,一行。
/// 是「某个值在一段范围里占多少」,用系统的 Gauge(苹果规范 gauges.md),不用进度条;样子见 DESIGN.md「容量条」
struct ContextGauge: View {
    let usage: ContextUsage

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Gauge(value: usage.fraction) { Text("上下文") }
                    .gaugeStyle(CapacityBarStyle())
                Text(amount)
            }
            if let percent = usage.cachedPercent { Text("缓存命中 \(percent)%") }
        }
        .font(DesignTokens.Typography.label.monospacedDigit())
        .foregroundStyle(SurfaceColors.secondaryText)
        .lineLimit(1)
        .fixedSize()
        .help(hint)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(summary + cacheNote)
    }

    /// 悬停提示:比读屏念的多一句离自动压缩还有多少
    var hint: String { summary + remaining + cacheNote }

    private var amount: String { "\(TokenCount.short(usage.used))/\(TokenCount.short(usage.window))" }

    private var budget: ContextBudget { ContextBudget(windowTokens: usage.window) }

    private var summary: String {
        let used = Int((usage.fraction * 100).rounded())
        let trigger = Int((budget.triggerRatio * 100).rounded())
        return "上下文 \(amount),已用 \(used)%;用到 \(trigger)% 时自动压缩对话。"
    }

    private var remaining: String {
        let left = budget.triggerTokens - usage.used
        return left > 0 ? "再用 \(TokenCount.short(left)) 会自动压缩。" : "下一步会自动压缩。"
    }

    private var cacheNote: String { usage.cachedPercent.map { "缓存命中 \($0)%" } ?? "" }
}

/// 容量条:一条胶囊形的槽,填到当前值的位置。语义与读屏由系统的 Gauge 给,这里只画样子
private struct CapacityBarStyle: GaugeStyle {
    private static let width: CGFloat = 56
    private static let height: CGFloat = 4
    /// 有占用但很少时填充至少这么宽,看得见
    private static let minimumFill: CGFloat = 4

    func makeBody(configuration: Configuration) -> some View {
        Capsule()
            .fill(SurfaceColors.fillActive)
            .frame(width: Self.width, height: Self.height)
            .overlay(alignment: .leading) {
                if configuration.value > 0 {
                    Capsule()
                        .fill(SurfaceColors.secondaryText)
                        .frame(width: max(Self.minimumFill, Self.width * configuration.value))
                }
            }
    }
}
