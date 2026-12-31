import AgentCore
import Charts
import StatusSurface
import SwiftUI

/// 用量走势:按用途叠起来的面积,指着某一天出竖线与读数。数字由卡片与横条念,图对读屏隐藏
struct UsageTrendChart: View {
    let figures: UsageFigures
    /// 指着第几天
    @State private var pointed: Int?

    var body: some View {
        Chart {
            ForEach(figures.layers) { layer in
                ForEach(figures.days.indices, id: \.self) { index in
                    AreaMark(x: .value("日期", index), y: .value("用量", figures.days[index].total(layer)))
                        .foregroundStyle(by: .value("用途", layer.rawValue))
                }
            }
            if let pointed, figures.days.indices.contains(pointed) { pointer(pointed) }
        }
        .chartForegroundStyleScale(domain: figures.layers.map(\.rawValue), range: figures.layers.map(\.tint))
        .chartLegend(position: .top, alignment: .leading, spacing: DesignTokens.Spacing.md)
        .chartXScale(domain: 0...figures.days.count - 1, range: .plotDimension(padding: DesignTokens.Spacing.lg))
        .chartYScale(domain: 0...max(figures.peak, 1))
        .chartXAxis {
            AxisMarks(preset: .aligned, values: labelled) { value in
                AxisValueLabel {
                    if let index = value.as(Int.self) { Text(figures.days[index].date, format: .dateTime.month(.defaultDigits).day()) }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: [figures.peak / 2, figures.peak]) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let tokens = value.as(Int.self) { Text(TokenCount.short(tokens)).monospacedDigit() }
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { area in
                Rectangle().fill(.clear).contentShape(.rect)
                    .onContinuousHover { pointed = day(under: $0, proxy, area) }
            }
        }
        .frame(height: 200)
        .accessibilityHidden(true)
    }

    /// 7 天每天都写日期,30 天隔几天写一个,从今天往回数
    private var labelled: [Int] {
        let last = figures.days.count - 1
        return Array(stride(from: last, through: 0, by: -max(last / 6, 1)))
    }

    private func day(under phase: HoverPhase, _ proxy: ChartProxy, _ area: GeometryProxy) -> Int? {
        guard case .active(let location) = phase, let plot = proxy.plotFrame.map({ area[$0] }), plot.contains(location),
              let index = proxy.value(atX: location.x - plot.minX, as: Double.self) else { return nil }
        return min(max(Int(index.rounded()), 0), figures.days.count - 1)
    }

    @ChartContentBuilder
    private func pointer(_ index: Int) -> some ChartContent {
        // 读数放在离边远的那一侧,不盖住竖线
        let isEarly = index < figures.days.count / 2
        RuleMark(x: .value("日期", index))
            .foregroundStyle(SurfaceColors.secondaryText)
            .lineStyle(StrokeStyle(lineWidth: 1))
            .annotation(position: isEarly ? .trailing : .leading, alignment: .top, spacing: DesignTokens.Spacing.sm,
                        overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                UsageReadout(day: figures.days[index], layers: figures.layers)
            }
    }
}

extension UsageLayer {
    /// 同一种蓝分深浅,不借状态色
    var tint: Color {
        switch self {
        case .dialogue: SurfaceColors.blue
        case .task: SurfaceColors.blue.opacity(0.45)
        case .other: SurfaceColors.secondaryText.opacity(0.35)
        }
    }
}

/// 指着的那一天:日期、总数、各用途多少、输入输出与缓存命中
private struct UsageReadout: View {
    let day: UsageFigures.Day
    let layers: [UsageLayer]
    private let outline = RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous)

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            Text(day.date, format: .dateTime.month().day().weekday())
                .foregroundStyle(SurfaceColors.secondaryText)
            Text(TokenCount.short(day.tally.total)).font(DesignTokens.Typography.bodyStrong)
            HStack(alignment: .top, spacing: DesignTokens.Spacing.lg) {
                column(layers.map { ($0.rawValue, TokenCount.short(day.total($0))) })
                column([("输入", TokenCount.short(day.tally.input)), ("输出", TokenCount.short(day.tally.output)),
                        ("缓存命中", UsageText.percent(day.tally.cachedFraction))])
            }
        }
        .font(DesignTokens.Typography.label)
        .monospacedDigit()
        .padding(DesignTokens.Spacing.sm)
        // 底下是实色的图,玻璃透上来读不清字:这一块用不透明的底
        .background(SurfaceColors.Glass.opaque, in: outline)
        .overlay(outline.strokeBorder(SurfaceColors.edge, lineWidth: 1))
        .fixedSize()
    }

    private func column(_ lines: [(name: String, value: String)]) -> some View {
        Grid(alignment: .leading, horizontalSpacing: DesignTokens.Spacing.sm, verticalSpacing: DesignTokens.Spacing.xs) {
            ForEach(lines, id: \.name) { line in
                GridRow {
                    Text(line.name).foregroundStyle(SurfaceColors.secondaryText)
                    Text(line.value).gridColumnAlignment(.trailing)
                }
            }
        }
    }
}
