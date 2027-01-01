import Foundation
import Provider
import StatusSurface
import SwiftUI

/// 顶栏上 Coding Plan 额度的写法:全的、挤的、悬停与读屏的
struct PlanQuotaText: Equatable {
    let full: String
    /// 挤不下时
    let compact: String
    let hint: String
    let isUsedUp: Bool

    init(_ reading: PlanQuotaMonitor.Reading, now: Date) {
        guard case .quota(let quota) = reading else {
            full = "额度查不到"
            compact = full
            hint = "智谱 Coding Plan 的额度没查到,1 分钟后再查"
            isUsedUp = false
            return
        }
        // 用完了几个,写最晚恢复的那个:它恢复了才真能用
        let blocking = quota.windows.filter(\.isUsedUp).max { ($0.resetsAt ?? .distantPast) < ($1.resetsAt ?? .distantPast) }
        isUsedUp = blocking != nil
        if let blocking {
            full = "\(blocking.span.title)额度用完" + (blocking.resetsAt.map { " · \(Self.clock($0, now: now)) 恢复" } ?? "")
            compact = "额度用完"
        } else {
            full = quota.windows.map { "\($0.span.title) \($0.usedPercent)%" }.joined(separator: " · ")
            compact = "额度 \(quota.windows.map(\.usedPercent).max() ?? 0)%"
        }
        hint = "智谱 Coding Plan 额度:" + quota.windows.map { window in
            "\(window.span.title)已用 \(window.usedPercent)%" + (window.resetsAt.map { ",\(Self.clock($0, now: now)) 重置" } ?? "")
        }.joined(separator: ";")
    }

    /// 当天的只写几点几分
    static func clock(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        let time = String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
        return calendar.isDate(date, inSameDayAs: now) ? time : "\(parts.month ?? 0) 月 \(parts.day ?? 0) 日 \(time)"
    }
}

/// 顶栏上 Coding Plan 的额度(docs/design/chat-window.md「顶栏」):只读,不能点。挤不下时换短写法,再不行就不出
struct PlanQuotaLabel: View {
    let monitor: PlanQuotaMonitor

    var body: some View {
        if let reading = monitor.reading {
            let text = PlanQuotaText(reading, now: Date())
            ViewThatFits(in: .horizontal) {
                label(text.full)
                label(text.compact)
                Color.clear.frame(width: 0, height: 0)
            }
            .foregroundStyle(text.isUsedUp ? SurfaceColors.text : SurfaceColors.secondaryText)
            .help(text.hint)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(text.hint)
        }
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(DesignTokens.Typography.label.monospacedDigit())
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, DesignTokens.Spacing.xs)
    }
}
