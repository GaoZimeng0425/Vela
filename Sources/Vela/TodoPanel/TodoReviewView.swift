import StatusSurface
import SwiftUI

/// 复盘(ADR-0065「象限与复盘」):只报事实——做完几条、记了几条、过期几条,近 7 天做完的按天列
struct TodoReviewView: View {
    @ObservedObject var controller: TodoPanelController

    var body: some View {
        let review = TodoReview(controller.book, now: Date(), calendar: .current)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: TodoPanelMetrics.rowSpacing) {
                Text("近 7 天做完 \(review.completedWeek) 条、记下 \(review.createdWeek) 条;近 30 天做完 \(review.completedMonth) 条;现在过期 \(review.overdue) 条。")
                    .font(DesignTokens.Typography.body)
                if review.days.isEmpty {
                    Text("近 7 天还没有做完的待办。")
                        .font(DesignTokens.Typography.caption).foregroundStyle(SurfaceColors.secondaryText)
                }
                ForEach(review.days) { day in
                    Text("\(day.day.formatted(.dateTime.month().day().weekday())) · \(day.items.count) 条")
                        .font(DesignTokens.Typography.label).foregroundStyle(SurfaceColors.secondaryText)
                        .padding(.top, DesignTokens.Spacing.sm)
                    ForEach(day.items, id: \.id) { TodoPanelRow(item: $0, controller: controller) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, TodoPanelMetrics.listInset)
            .padding(.bottom, TodoPanelMetrics.bottomInset)
        }
        .scrollFade()
    }
}
