import AgentCore
import Session
import StatusSurface
import SwiftUI

/// 「用量」页(ADR-0071):先摆上次存的每日账,后台重算完再换上
struct UsageSettingsPage: View {
    @EnvironmentObject private var env: AppEnvironment
    @State private var rows: [UsageRow]?

    var body: some View {
        UsageForm(rows: rows)
            .task {
                let stored = await env.usageDays.rows()
                if !stored.isEmpty { rows = stored }
                rows = await env.recountUsage()
            }
    }
}

/// 用量的全部内容:设置「用量」页与对话窗口顶栏点开的那张是同一份
struct UsageForm: View {
    /// nil = 还没读出来
    let rows: [UsageRow]?
    var now = Date()
    @State private var span = 7

    var body: some View {
        let figures = UsageFigures(rows: rows ?? [], span: span, now: now)
        Form {
            if rows?.isEmpty == false {
                Section {
                    Picker("范围", selection: $span) {
                        Text("7 天").tag(7)
                        Text("30 天").tag(30)
                    }
                    .pickerStyle(.segmented)
                    UsageCards(figures: figures)
                }
                Section("走势") { UsageTrendChart(figures: figures) }
                year
                Section {
                    ForEach(figures.models) { UsageModelRow(model: $0, largest: figures.models.first?.tally.total ?? 0) }
                } header: {
                    Text("按模型")
                } footer: {
                    if figures.tally.unreported > 0 { SectionFooter("有 \(figures.tally.unreported) 次没报用量,只计了次数。") }
                }
            }
        }
        .formStyle(.grouped)
        .frame(minHeight: 180) // 空着时也放得下那张卡
        .overlay {
            if rows?.isEmpty == true {
                EmptyStateCard(icon: SettingsPage.usage.symbol, text: "还没有用量").padding(DesignTokens.Spacing.xl)
            }
        }
    }

    /// 一年的日历,不随上面的范围变
    private var year: some View {
        let year = UsageCalendar(rows: rows ?? [], now: now)
        return Section {
            UsageCalendarView(year: year)
        } header: {
            Text("一年")
        } footer: {
            let since = year.since.map { "账从 \($0.formatted(.dateTime.year().month().day())) 起,之前没有记录。" } ?? ""
            SectionFooter("过去 52 周有 \(year.used) 天用过,合计 \(TokenCount.short(year.total))。\(since)")
        }
    }
}

/// 四个数:今日、这一段合计、日均、缓存命中。一行放不下排成两行
private struct UsageCards: View {
    let figures: UsageFigures

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: DesignTokens.Spacing.md) {
                sums
                rates
            }
            VStack(spacing: DesignTokens.Spacing.md) {
                HStack(alignment: .top, spacing: DesignTokens.Spacing.md) { sums }
                HStack(alignment: .top, spacing: DesignTokens.Spacing.md) { rates }
            }
        }
    }

    private var sums: some View {
        let span = figures.days.count
        return Group {
            card("今日", TokenCount.short(figures.today), UsageText.change(figures.todayChange, than: "昨日"))
                .help("今天还没过完:按已过的时间折算成全天再和昨天比,不足 6 小时按 6 小时算。大数字是实际用量")
            card("\(span) 天合计", TokenCount.short(figures.tally.total),
                 UsageText.change(figures.totalChange, than: span == 7 ? "上周" : "上月"))
                .help("和再往前的 \(span) 天比")
        }
    }

    private var rates: some View {
        Group {
            card("日均", TokenCount.short(figures.average), Text("峰值 \(TokenCount.short(figures.peak))/天"))
            card("缓存命中", UsageText.percent(figures.tally.cachedFraction), Text("占输入的比例"))
        }
    }

    private func card(_ title: String, _ value: String, _ note: Text) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            Text(title).font(DesignTokens.Typography.label).foregroundStyle(SurfaceColors.secondaryText)
            Text(value).font(DesignTokens.Typography.title)
            note.font(DesignTokens.Typography.label).foregroundStyle(SurfaceColors.secondaryText)
        }
        .monospacedDigit()
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct UsageModelRow: View {
    let model: UsageFigures.Model
    let largest: Int

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: DesignTokens.Spacing.md) {
                Text(model.name).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(TokenCount.short(model.tally.total))
                Text("输出 \(TokenCount.short(model.tally.output))").foregroundStyle(SurfaceColors.secondaryText)
                Text("\(model.tally.requests) 次").foregroundStyle(SurfaceColors.secondaryText)
            }
            .monospacedDigit()
            GeometryReader { area in
                Capsule().fill(SurfaceColors.blue)
                    .frame(width: max(area.size.width * CGFloat(model.tally.total) / CGFloat(max(largest, 1)), area.size.height))
            }
            .frame(height: DesignTokens.Spacing.xs)
            .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
    }
}

enum UsageText {
    static func percent(_ fraction: Double?) -> String {
        fraction.map { "\(Int(($0 * 100).rounded()))%" } ?? "—"
    }

    /// 「↑ 12% 较昨日」;没有可比的写「— 较昨日」
    static func change(_ change: Double?, than base: String) -> Text {
        guard let change else { return Text("— 较\(base)") }
        let arrow = change < 0 ? Text(Image(systemName: "arrow.down")).accessibilityLabel("少") : Text(Image(systemName: "arrow.up"))
            .accessibilityLabel("多")
        return Text("\(arrow) \(percent(abs(change))) 较\(base)")
    }
}
