import StatusSurface
import SwiftUI

/// 输入框的「/ 与 $ 命令弹窗」(照 ZCode 的 MentionPanel):浮在输入卡片正上方,底与输入卡片同一张玻璃(RaisedGlassCard),行的高亮同权限档下拉单。
/// 分组各带一个小标题;每行是名字(/new、$name)加一句说明,都截成一行;当前那一档的思考强度右侧打勾。
/// 超过最大高度就滚动,键盘移到的那行自己滚进可见区
struct ComposerMenuList: View {
    @ObservedObject var model: ComposerMenuModel

    var body: some View {
        let state = model.state
        let selectedID = state.selected?.id
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(state.sections, id: \.kind) { section in
                        Text(section.title)
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.top, 6)
                            .padding(.bottom, 2)
                        if let hint = section.hint {
                            Text(hint)
                                .font(DesignTokens.Typography.caption)
                                .foregroundStyle(.tertiary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                        }
                        ForEach(section.items) { item in
                            row(item, highlighted: item.id == selectedID).id(item.id)
                        }
                    }
                }
                .padding(4)
            }
            .scrollIndicators(.automatic)
            .onChange(of: selectedID) { _, id in
                if let id { proxy.scrollTo(id) }  // 不加锚点:已经看得见就不动,看不见才挪到最近的一边
            }
        }
        .frame(maxHeight: Self.maxHeight)
        .fixedSize(horizontal: false, vertical: true)
        // 内容先裁进圆角:滚动时高亮行贴着上下边也不露直角
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous))
        .modifier(RaisedGlassCard(radius: DesignTokens.Radius.md))  // 同权限档下拉单:与输入卡片同一张玻璃
        .onHover { model.setPointerInside($0) }  // 指针在弹窗上时输入框失焦不收(点击还在路上)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(state.active?.trigger == .skill ? "Skills" : "命令与 Skills")
    }

    private func row(_ item: ComposerSuggestion, highlighted: Bool) -> some View {
        // 不用 Button:点击手势不抢键盘焦点,输入框不失焦(失焦收起另有下一拍的缓冲,见 ComposerMenuModel.editingEnded)
        HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(item.title)
                    .font(DesignTokens.Typography.body)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .layoutPriority(1)
                Text(item.detail)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
                if item.isCurrent {
                    Image(systemName: "checkmark")
                        .font(DesignTokens.Typography.iconSm)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("当前")
                }
            }
            // 行的内边距与权限档下拉单的行一致(上下 8、左 8、右 10)
            .padding(.top, 8)
            .padding(.bottom, 8)
            .padding(.leading, 8)
            .padding(.trailing, 10)
            .contentShape(Rectangle())
            .onTapGesture { model.pick(item) }
            .background(MenuRowHighlight(isOn: highlighted))
            .onHover { over in if over { model.hover(item) } }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { model.pick(item) }
    }

    /// 弹窗最高多高(约 8 行),再多就滚动;DESIGN.md 没给这处的数,按 ZCode 面板的高度定
    static let maxHeight: CGFloat = 280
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
            .overlayPreferenceValue(ComposerMenuAnchorKey.self) { anchor in
                if let model { ComposerMenuLayer(anchor: anchor, model: model) }
            }
            .onAppear(perform: connect)
            .onDisappear { model?.close() }
            // 窗口不再是 key(切去了别的应用或别的窗口):收起,同权限档下拉单
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in model?.close() }
    }
}

/// 命令弹窗那一层:盖在对话窗口内容之上,与输入卡片同宽,底边浮在卡片顶边上方一点。
/// 锚点报的是输入框本身,卡片比它左右各宽 `cardInset`、上面多 `cardTopInset`(ChatStyle 里与输入卡片共用的内边距)
struct ComposerMenuLayer: View {
    let anchor: Anchor<CGRect>?
    @ObservedObject var model: ComposerMenuModel

    var body: some View {
        if model.state.isOpen, let anchor {
            GeometryReader { proxy in
                let field = proxy[anchor]
                // 底下垫的透明层不接点击:点输入框照常挪光标,点别处靠输入框失焦收起
                ZStack(alignment: .bottomLeading) {
                    Color.clear.allowsHitTesting(false)
                    ComposerMenuList(model: model)
                        .frame(width: field.width + Self.cardInset * 2)
                        .padding(.leading, field.minX - Self.cardInset)
                        .padding(.bottom, proxy.size.height - field.minY + Self.cardTopInset + Self.gap)
                }
            }
        }
    }

    /// 输入卡片比输入框左右各宽多少、上面多多少:与 ChatView.inputCard 同一份常量
    static let cardInset = ChatStyle.composerInset
    static let cardTopInset = ChatStyle.composerTopInset
    /// 弹窗底边与卡片顶边之间的空
    static let gap: CGFloat = 6
}

/// 输入框在窗口里的位置:命令弹窗按它定位(浮在输入卡片正上方)
struct ComposerMenuAnchorKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}
