import AgentCore
import StatusSurface
import SwiftUI

/// 一年的热力格子:指着一格看那天用了多少。格子对读屏隐藏,合计由下面那行念
struct UsageCalendarView: View {
    let year: UsageCalendar
    private let gap: CGFloat = 2

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            months
            HStack(alignment: .top, spacing: gap) {
                ForEach(year.columns.indices, id: \.self) { index in
                    VStack(spacing: gap) {
                        ForEach(year.columns[index]) { cell($0) }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func cell(_ cell: UsageCalendar.Cell) -> some View {
        RoundedRectangle(cornerRadius: gap, style: .continuous)
            .fill(Self.fill(cell.level))
            .aspectRatio(1, contentMode: .fit)
            .help(Self.readout(cell))
    }

    /// 换了月的那一列上写月份
    private var months: some View {
        GeometryReader { area in
            let step = (area.size.width + gap) / CGFloat(max(year.columns.count, 1))
            ForEach(starts, id: \.index) { start in
                Text(start.date, format: .dateTime.month(.abbreviated))
                    .font(DesignTokens.Typography.label)
                    .foregroundStyle(SurfaceColors.secondaryText)
                    .fixedSize()
                    .offset(x: CGFloat(start.index) * step)
            }
        }
        .frame(height: DesignTokens.Spacing.lg)
    }

    /// 每个月头一列;最右边放不下字的那两列不写
    private var starts: [(index: Int, date: Date)] {
        let calendar = Calendar.current
        let first = year.columns.map { $0.first?.date ?? .distantPast }
        return first.indices.dropFirst().filter { index in
            index < first.count - 2 && !calendar.isDate(first[index], equalTo: first[index - 1], toGranularity: .month)
        }.map { ($0, first[$0]) }
    }

    /// 和走势同一种蓝分深浅;没记账的格子比「没用」更淡
    private static func fill(_ level: Int?) -> Color {
        switch level {
        case nil: SurfaceColors.secondaryText.opacity(0.07)
        case 0: SurfaceColors.secondaryText.opacity(0.18)
        case let level?: SurfaceColors.blue.opacity(0.25 * Double(level))
        }
    }

    private static func readout(_ cell: UsageCalendar.Cell) -> String {
        let day = cell.date.formatted(.dateTime.month().day().weekday())
        return cell.level == nil ? "\(day):那时还没开始记" : "\(day):\(TokenCount.short(cell.total))"
    }
}
