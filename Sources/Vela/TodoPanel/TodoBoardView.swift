import StatusSurface
import SwiftUI

/// 看板上的一列(ADR-0065):用户定的列,或最后那列虚拟的「已完成」
struct TodoBoardColumn: Identifiable, Equatable {
    enum Kind: Equatable {
        case user(TodoColumn)
        case done
    }

    let kind: Kind
    /// 这一列里的条:用户列里是没做完的(排序同「全部」);「已完成」里按完成时刻倒序,最多 `doneLimit` 条
    let items: [TodoItem]
    /// 「已完成」列没列出来的条数
    var omitted = 0

    /// 「已完成」列最多列几条(做完的会越攒越多;全在清单的「已完成」里)
    static let doneLimit = 30

    var id: String {
        switch kind {
        case .user(let column): "col-\(column.id)"
        case .done: "done"
        }
    }

    /// 用户定的那一列;「已完成」是 nil
    var column: TodoColumn? {
        switch kind {
        case .user(let column): column
        case .done: nil
        }
    }

    var isDone: Bool { column == nil }
    var name: String { column?.name ?? TodoColumn.doneName }

    /// 拖着的卡带的载荷:`todo:` 加编号。带前缀是为了只认自家的卡——别的应用拖来一段恰好是数字的文字,落在列上不算(评审建议 5)
    static func payload(for item: TodoItem) -> String { "todo:\(item.id)" }

    /// 载荷变回编号;不是自家的格式为 nil
    static func itemID(from payload: String) -> Int? {
        guard payload.hasPrefix("todo:") else { return nil }
        return Int(payload.dropFirst("todo:".count))
    }
}

/// 看板(docs/design/todo-panel.md「看板」;ADR-0065):横着排的几列,列里是卡片,拖卡换列。
/// 照 WorkPanel 的两条:落点挂在**列容器**上(嵌在 ScrollView 里每张卡各自的落点在 macOS 上不可靠,会穿透到外层);
/// 松手后晚一点再落库(系统的拖拽影像松手后还在光标处淡出约 0.3 秒,立刻换位会与它重叠)
struct TodoBoardView: View {
    @ObservedObject var controller: TodoPanelController

    /// 列的最小宽:再窄一列放不下两行标题
    private static let minColumnWidth: CGFloat = 220
    private static let columnSpacing = DesignTokens.Spacing.md
    private static let boardInset = DesignTokens.Spacing.sm
    /// 末尾「添加一列…」那一竖条的宽
    private static let addWidth: CGFloat = 52

    var body: some View {
        let columns = controller.boardColumns
        GeometryReader { geo in
            // 等宽列:放得下就均分(扣掉外留白、列间距与「添加一列…」那一竖条);列多到放不下时退回最小宽、横向滚
            let count = CGFloat(columns.count)
            let width = max(Self.minColumnWidth,
                            (geo.size.width - Self.boardInset * 2 - Self.columnSpacing * count - Self.addWidth) / count)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: Self.columnSpacing) {
                    ForEach(columns) { column in
                        TodoBoardColumnView(column: column, width: width, controller: controller)
                    }
                    addColumn
                }
                .padding(Self.boardInset)
            }
            .scrollFade(.horizontal) // 列多到横向滚时两头渐隐(DESIGN.md「滚动区的边缘」)
        }
    }

    /// 末尾那一竖条:面板不成为键盘焦点、打不了字,点一下把引子填进对话窗口的输入框,名字在那里补(ADR-0065 第 7 条)
    private var addColumn: some View {
        Button { controller.requestAddColumn() } label: {
            VStack(spacing: DesignTokens.Spacing.xs) {
                Image(systemName: "plus").font(DesignTokens.Typography.iconMd)
                Text("添加一列…").font(DesignTokens.Typography.caption)
            }
            .foregroundStyle(SurfaceColors.secondaryText)
            .frame(width: Self.addWidth)
            .padding(.vertical, DesignTokens.Spacing.sm)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("在对话窗口里补一个列名")
        .accessibilityLabel("添加一列")
    }
}

/// 一列:列头(名字、条数、「⋯」)+ 卡片。整列是落点
private struct TodoBoardColumnView: View {
    let column: TodoBoardColumn
    let width: CGFloat
    @ObservedObject var controller: TodoPanelController
    /// 拖着的卡悬在这一列上
    @State private var isTargeted = false
    /// 删这一列等用户确认
    @State private var isConfirmingRemoval = false

    private var canRemove: Bool { controller.book.columns.count > 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: 6) {
                Text(column.name).font(DesignTokens.Typography.bodyStrong).lineLimit(1)
                Text("\(column.items.count + column.omitted)").font(DesignTokens.Typography.caption)
                    .foregroundStyle(SurfaceColors.secondaryText)
                    .accessibilityLabel("\(column.items.count + column.omitted) 条")
                Spacer(minLength: 0)
                if let user = column.column { moreMenu(user) }
            }
            ScrollView(showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                    if column.items.isEmpty { emptyText }
                    ForEach(column.items, id: \.id) { item in
                        TodoBoardCard(item: item, controller: controller)
                    }
                    if column.omitted > 0 {
                        Text("还有 \(column.omitted) 条做完的,在「已完成」清单里看")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(SurfaceColors.secondaryText)
                            .padding(.vertical, DesignTokens.Spacing.sm)
                    }
                }
            }
            .scrollFade()
        }
        .padding(DesignTokens.Spacing.sm + 2)
        .frame(width: width)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
            .fill(isTargeted ? SurfaceColors.fillHover : SurfaceColors.fill))
        .dropDestination(for: String.self) { payloads, _ in
            guard let id = payloads.first.flatMap(TodoBoardColumn.itemID(from:)) else { return false }
            // 晚 0.35 秒再换位:盖过拖拽影像淡出的那一段(见文件头)
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(0.35))
                controller.move(id, to: column)
            }
            return true
        } isTargeted: { isTargeted = $0 }
    }

    /// 列头「⋯」:改名走对话窗口的引子;删列没有撤销,先确认(只剩一列时灰)
    private func moreMenu(_ user: TodoColumn) -> some View {
        MoreMenu(label: "\(user.name) 的更多操作") {
            Button("改名…") { controller.requestRenameColumn(user) }
            Divider()
            Button("删除这一列…", role: .destructive) { isConfirmingRemoval = true }
                .disabled(!canRemove)
        }
        .confirmationDialog("删除「\(user.name)」这一列?", isPresented: $isConfirmingRemoval, titleVisibility: .visible) {
            Button("删除", role: .destructive) { controller.removeColumn(user) }
        } message: {
            if !column.items.isEmpty, let first = controller.book.columns.first(where: { $0.id != user.id }) {
                Text("里面的 \(column.items.count) 条待办会挪到「\(first.name)」。")
            }
        }
    }

    /// 空列说这里会出现什么(DESIGN.md「空与错」)
    private var emptyText: some View {
        let text = column.isDone ? "做完的会到这里" : (column.column == controller.book.columns.first ? "新记的待办会到这里,也可以从别的列拖进来" : "把卡片拖到这里")
        return Text(text)
            .font(DesignTokens.Typography.caption)
            .foregroundStyle(SurfaceColors.secondaryText)
            .padding(.vertical, DesignTokens.Spacing.sm)
    }
}

/// 一张卡:清单那一行(标题放到两行)套一层可点的填充;整张可拖,载荷是「todo:编号」。拖着走的那张就是卡片本身
/// (不另画拖拽预览:材质不让用、填充色又是半透明的,垫不出一块实的底)
private struct TodoBoardCard: View {
    let item: TodoItem
    @ObservedObject var controller: TodoPanelController

    var body: some View {
        TodoPanelRow(item: item, controller: controller, titleLines: 2, moveTargets: controller.boardColumns)
            .padding(.horizontal, DesignTokens.Spacing.sm + 2)
            .padding(.vertical, DesignTokens.Spacing.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous).fill(SurfaceColors.fillHover))
            .draggable(TodoBoardColumn.payload(for: item))
    }
}
