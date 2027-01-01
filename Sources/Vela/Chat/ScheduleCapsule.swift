import Foundation
import Observation
import StatusSurface
import SwiftUI

/// 对话窗口那一粒定时胶囊与点开的单子:还会响的与暂停着的定时有几条、下次什么时候(docs/design/chat-window.md「输入卡片」;
/// 2027-01-01 用户要求「待办旁边加个定时任务」)。单放一个可观察对象,与 `TodoCapsuleOffer` 同一个理由
@MainActor
@Observable
final class ScheduleCapsuleOffer {
    /// 单子里的一行
    struct Entry: Identifiable, Equatable {
        /// 配置里的名字
        let id: String
        let title: String
        /// 时间表与此刻的状态:「每天 09:00 · 下次 …」
        let detail: String
    }

    /// 空 = 胶囊不出
    private(set) var entries: [Entry] = []
    var isOpen = false
    /// 单子底下那一行:去设置的「Webhook 与定时」页改
    let manage: @MainActor () -> Void
    private let snapshot: @MainActor () -> ScheduleSnapshot

    init(snapshot: @escaping @MainActor () -> ScheduleSnapshot, manage: @escaping @MainActor () -> Void) {
        self.snapshot = snapshot
        self.manage = manage
    }

    /// 定时那边每看完一遍就来一次(配置变了、响过、醒来、时钟或时区变了)
    func refresh(now: Date = Date(), calendar: Calendar = .autoupdatingCurrent) {
        let latest = Self.entries(snapshot(), now: now, calendar: calendar)
        if entries != latest { entries = latest }
        if latest.isEmpty { isOpen = false }
    }

    /// 建的与内置的梦境都列,已结束的一次性项不列(设置页里还在);最先响的在前,暂停的在最后
    static func entries(_ snapshot: ScheduleSnapshot, now: Date, calendar: Calendar) -> [Entry] {
        snapshot.load.config.allSchedules
            .filter { !ScheduleStatus.isFinished($0, history: snapshot.history[$0.name], now: now, calendar: calendar) }
            .map { item in (item, item.paused ? .distantFuture : item.spec.nextSlot(after: now, calendar: calendar) ?? .distantFuture) }
            .sorted { $0.1 < $1.1 }
            .map { item, _ in
                let state = ScheduleStatus.parts(item, history: snapshot.history[item.name], now: now, calendar: calendar).first
                return Entry(id: item.name, title: item.title ?? item.name,
                             detail: [item.spec.summary, state].compactMap(\.self).joined(separator: " · "))
            }
    }
}

/// 定时的单子挂到对话窗口内容上的接线:外壳、位置与收起的规矩同底排的下拉单(ComposerSelectorHookup)。
/// 不动输入框的焦点;接着打字就收起
struct ScheduleListHookup: ViewModifier {
    let offer: ScheduleCapsuleOffer?
    let draft: String
    @State private var keys = SelectorMenuKeys()

    /// 与权限档那张同宽
    private static let width: CGFloat = 296

    func body(content: Content) -> some View {
        content
            .overlayPreferenceValue(ComposerCardAnchorKey.self) { card in
                if let offer, offer.isOpen, let card {
                    ComposerPopupLayer(card: card, maxWidth: Self.width, onTapOutside: { offer.isOpen = false }) { maxHeight in
                        ScheduleList(offer: offer, maxHeight: maxHeight)
                    }
                }
            }
            .onChange(of: offer?.isOpen == true) { _, open in
                guard open else { return keys.remove() }
                // 只接管 Esc,别的键照常给输入框
                keys.install { action in
                    guard action == .close else { return false }
                    offer?.isOpen = false
                    return true
                }
            }
            .onChange(of: draft) { offer?.isOpen = false }
            .onDisappear {
                keys.remove()
                offer?.isOpen = false
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in offer?.isOpen = false }
    }
}

/// 单子本身:每条定时两行字,只看不点;底下钉一行「在设置中管理…」
private struct ScheduleList: View {
    let offer: ScheduleCapsuleOffer
    let maxHeight: CGFloat
    @State private var pointed = PointedRow<String>()
    @State private var manageHovered = false

    var body: some View {
        ComposerPopupShell(selection: nil, maxHeight: maxHeight, pointed: pointed, header: { Color.clear.frame(height: 0) }, rows: {
            ForEach(offer.entries) { entry in
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.title).font(DesignTokens.Typography.body).foregroundStyle(.primary).lineLimit(1)
                    Text(entry.detail).font(DesignTokens.Typography.caption).foregroundStyle(ComposerPopup.detailColor).lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .composerPopupRow()
                .accessibilityElement(children: .combine)
            }
        }, footer: { manageRow })
    }

    private var manageRow: some View {
        VStack(spacing: 0) {
            Rectangle().fill(SurfaceColors.edge).frame(height: 1)
            Button {
                offer.isOpen = false
                offer.manage()
            } label: {
                Text("在设置中管理…")
                    .font(DesignTokens.Typography.body)
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .composerPopupRow()
            }
            .buttonStyle(.plain)
            .background(MenuRowHighlight(isOn: manageHovered))
            .onHover { manageHovered = $0 }
            .padding(ComposerPopup.inset)
        }
    }
}
