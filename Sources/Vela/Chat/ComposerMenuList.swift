import StatusSurface
import SwiftUI

/// 输入框的「/ 与 $ 命令弹窗」(照 ZCode 的 MentionPanel):浮在输入卡片正上方,外壳与行的尺寸同权限档下拉单(ComposerPopupShell)。
/// 分组各带一个小标题;每行是名字(/new、$name)加一句说明,都截成一行;当前那一档的思考强度右侧打勾
struct ComposerMenuList: View {
    @ObservedObject var model: ComposerMenuModel
    var maxHeight = ComposerPopup.maxHeight
    @State private var pointed = PointedRow<String>()

    var body: some View {
        let state = model.state
        let selectedID = state.selected?.id
        ComposerPopupShell(selection: selectedID, maxHeight: maxHeight, pointed: pointed) {
            ForEach(state.sections, id: \.kind) { section in
                ComposerPopupTitle(section.title)
                if section.isLoading {
                    Skeleton(label: section.hint ?? "") {
                        ForEach([96, 72, 112] as [CGFloat], id: \.self) { name in
                            HStack(spacing: ComposerPopup.rowSpacing) {
                                SkeletonLine(width: name)
                                SkeletonLine(width: 160)
                            }
                            .composerPopupRow()
                        }
                    }
                } else if let hint = section.hint {
                    Text(hint)
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(ComposerPopup.detailColor)
                        .padding(.horizontal, ComposerPopup.rowSideInset)
                        .padding(.vertical, 6)
                }
                ForEach(section.items) { item in
                    row(item, highlighted: item.id == selectedID).id(item.id).scrollFadeTarget(item.id)
                }
            }
        }
        .onHover { model.setPointerInside($0) } // 指针在弹窗上时输入框失焦不收(点击还在路上)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(state.active?.trigger == .skill ? "Skills" : "命令与 Skills")
    }

    private func row(_ item: ComposerSuggestion, highlighted: Bool) -> some View {
        // 不用 Button:点击手势不抢键盘焦点,输入框不失焦(失焦收起另有下一拍的缓冲,见 ComposerMenuModel.editingEnded)
        HStack(alignment: .firstTextBaseline, spacing: ComposerPopup.rowSpacing) {
            Text(item.title)
                .font(DesignTokens.Typography.body)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .layoutPriority(1)
            Text(item.detail)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(ComposerPopup.detailColor)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            if item.isCurrent {
                Image(systemName: "checkmark")
                    .font(DesignTokens.Typography.iconSm)
                    .foregroundStyle(SurfaceColors.secondaryTextOnGlass)
                    .accessibilityLabel("当前")
            }
        }
        .composerPopupRow()
        .onTapGesture { model.pick(item) }
        .background(MenuRowHighlight(isOn: highlighted))
        .onHover { over in
            guard over else { return }
            pointed.id = item.id
            model.hover(item)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { model.pick(item) }
    }
}

/// 命令弹窗挂到对话窗口内容上的全部接线:浮层、/permission 打开权限档下拉单、窗口不再是 key 或内容消失时收起。
/// ChatView 只留一行 `.modifier(ComposerMenuHookup(...))`
struct ComposerMenuHookup: ViewModifier {
    let model: ComposerMenuModel?
    /// 输入框下方的权限档下拉单开没开(nil = 没有权限档菜单,/permission 不列)
    let permissionMenuOpen: Binding<Bool>?

    private func connect() {
        guard let model else { return }
        if let open = permissionMenuOpen {
            model.openPermissionMenu = { open.wrappedValue = true }
        } else {
            model.openPermissionMenu = nil
        }
    }

    func body(content: Content) -> some View {
        content
            .overlayPreferenceValue(ComposerCardAnchorKey.self) { card in
                if let model { ComposerMenuLayer(card: card, model: model) }
            }
            .onAppear(perform: connect)
            .onDisappear { model?.close() }
            // 窗口不再是 key(切去了别的应用或别的窗口):收起,同权限档下拉单
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in model?.close() }
    }
}

/// 命令弹窗那一层:与输入卡片同宽。不接「点别处」:点输入框照常挪光标,点别处靠输入框失焦收起
struct ComposerMenuLayer: View {
    let card: Anchor<CGRect>?
    @ObservedObject var model: ComposerMenuModel

    var body: some View {
        if model.state.isOpen, let card {
            ComposerPopupLayer(card: card) { ComposerMenuList(model: model, maxHeight: $0) }
        }
    }
}
