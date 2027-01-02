import StatusSurface
import SwiftUI

/// 模型的下拉单(照 ZCode 的模型单子,2026-12-30 用户给了参考图;docs/design/chat-window.md「模型选择器」):
/// 顶上一行搜索框(打开时焦点在它里面),中间平铺的模型(放不下才滚),底下隔一道细线是思考强度与那条条。
/// 外壳、位置与行同权限档那一张
struct ModelMenuList: View {
    @ObservedObject var info: ComposerModelInfo
    /// 键盘高亮:前面几号是行,`rows.count` 那一号是思考强度(左右键换档)
    @Binding var highlighted: Int
    var maxHeight = ComposerPopup.maxHeight
    let pick: (Int) -> Void
    @State private var pointed = PointedRow<Int>()
    @FocusState private var searchFocused: Bool

    var body: some View {
        let rows = info.rows
        ComposerPopupShell(selection: highlighted, maxHeight: maxHeight, pointed: pointed, header: { search }, rows: {
            if rows.isEmpty {
                Text("没有对上的模型")
                    .font(DesignTokens.Typography.body)
                    .foregroundStyle(ComposerPopup.detailColor)
                    .padding(.horizontal, ComposerPopup.rowSideInset)
                    .padding(.vertical, ComposerPopup.rowVerticalInset)
            }
            ForEach(Array(rows.enumerated()), id: \.offset) { index, item in
                SelectorMenuRow(index: index, isCurrent: info.isCurrent(item), highlighted: $highlighted, pointed: pointed,
                                accessibilityLabel: item.accessibilityLabel, pick: { pick(index) }) {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        Text(item.ref.model)
                            .font(DesignTokens.Typography.body)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if item.seesImages { VisionTag() }
                        if item.isAmbiguous {
                            Text(item.provider).font(DesignTokens.Typography.caption).foregroundStyle(ComposerPopup.detailColor).lineLimit(1)
                        }
                    }
                }
            }
        }, footer: { effort(highlighted: highlighted == rows.count) })
            // 等单子挂稳再要焦点:太早要会被丢掉
            .onAppear { DispatchQueue.main.async { searchFocused = true } }
            // 过滤变了,高亮回到当前模型上(不在列就第一行)
            .onChange(of: rows) { _, filtered in highlighted = filtered.firstIndex(where: info.isCurrent) ?? 0 }
            .onDisappear { info.query = "" } // 下次打开从头列
    }

    /// 顶上一行:「模型」与搜索框。字与行里的名称对齐
    private var search: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            Text("模型")
                .font(DesignTokens.Typography.body)
                .foregroundStyle(SurfaceColors.secondaryTextOnGlass)
                .accessibilityHidden(true) // 搜索框自己念得出是搜什么的
            Image(systemName: "magnifyingglass")
                .font(DesignTokens.Typography.iconXs)
                .foregroundStyle(SurfaceColors.secondaryTextOnGlass)
            TextField("搜索模型...", text: $info.query)
                .textFieldStyle(.plain)
                .font(DesignTokens.Typography.body)
                .focused($searchFocused)
                .accessibilityLabel("搜索模型")
        }
        .padding(.horizontal, ComposerPopup.rowSideInset)
        .padding(.top, ComposerPopup.inset)
        .padding(.bottom, DesignTokens.Spacing.xs)
    }

    /// 底下:一道细线、「思考强度」与当前的档、那条条。只在决策模型认思考强度时有。
    /// 包在一层 VStack 里:外壳的排法要头、行、尾各是**一个**视图,拆成几件的话排法只当「整张都是行」、头尾就不让位了
    private func effort(highlighted on: Bool) -> some View {
        VStack(spacing: 0) {
            if info.showsEffort {
                Rectangle().fill(SurfaceColors.edge).frame(height: 1)
                HStack(spacing: ComposerPopup.rowSpacing) {
                    Text("思考强度").font(DesignTokens.Typography.body).foregroundStyle(SurfaceColors.secondaryTextOnGlass)
                    Text(ComposerCommands.effortLabel(info.effort)).font(DesignTokens.Typography.body).foregroundStyle(SurfaceColors.text)
                    Spacer(minLength: 0)
                }
                .accessibilityHidden(true) // 读屏念的是那条条(名字加当前的档)
                .composerPopupRow()
                .background(MenuRowHighlight(isOn: on)) // 键盘走到这一档时,同行的悬停高亮
                .padding(.horizontal, ComposerPopup.inset)
                EffortBar(levels: ModelPreferences.effortLevels, current: info.effort) { info.setEffort($0) }
                    .padding(.horizontal, ComposerPopup.rowSideInset)
                    .padding(.bottom, ComposerPopup.rowVerticalInset)
            }
            if !info.pinned.isGlobal {
                Text("main.json 写了主 Agent 的模型或强度,在这里改只到下次重启或改配置为止")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(ComposerPopup.detailColor)
                    .padding(.horizontal, ComposerPopup.rowSideInset)
                    .padding(.bottom, ComposerPopup.rowVerticalInset)
            }
        }
    }
}

/// 模型行上的「视觉」标记:能看图的模型才带(DESIGN.md「徽标」末尾)。胶囊的底同 chip,字用说明文字的灰
struct VisionTag: View {
    var body: some View {
        Text("视觉")
            .font(DesignTokens.Typography.label)
            .foregroundStyle(SurfaceColors.secondaryTextOnGlass)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(SurfaceColors.fillHover))
    }
}
