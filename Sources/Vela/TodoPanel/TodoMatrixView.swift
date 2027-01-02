import StatusSurface
import SwiftUI

/// 象限(ADR-0065「象限与复盘」):没做完的按重要、紧急分四格。只看分布,不拖动;改优先级与到期走卡片的「⋯」
struct TodoMatrixView: View {
    @ObservedObject var controller: TodoPanelController

    var body: some View {
        let items = TodoQuery.items(controller.book, view: .all, now: Date(), calendar: .current).filter(controller.shows)
        let groups = Dictionary(grouping: items) { TodoQuadrant.of($0, now: Date(), calendar: .current) }
        VStack(spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                box(.urgentImportant, groups)
                box(.important, groups)
            }
            HStack(spacing: DesignTokens.Spacing.sm) {
                box(.urgent, groups)
                box(.neither, groups)
            }
            TodoAddButton(title: "添加待办…") { controller.requestAdd() }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, TodoPanelMetrics.listInset)
        .padding(.bottom, TodoPanelMetrics.bottomInset)
    }

    private func box(_ quadrant: TodoQuadrant, _ groups: [TodoQuadrant: [TodoItem]]) -> some View {
        let items = groups[quadrant] ?? []
        return VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: 6) {
                Text(quadrant.label).font(DesignTokens.Typography.bodyStrong)
                Text("\(items.count)").font(DesignTokens.Typography.caption).foregroundStyle(SurfaceColors.secondaryText)
                    .accessibilityLabel("\(items.count) 条")
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: TodoPanelMetrics.rowSpacing) {
                    ForEach(items, id: \.id) { TodoPanelRow(item: $0, controller: controller) }
                }
            }
            .scrollFade()
        }
        .padding(DesignTokens.Spacing.sm + 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous).fill(SurfaceColors.fill))
    }
}
