import Foundation
import Observation
import StatusSurface
import SwiftUI

/// 定时胶囊与面板「定时」那一格共用的数据:还会响的与暂停着的定时有几条、下次什么时候(docs/design/chat-window.md「输入卡片」、
/// docs/design/todo-panel.md「定时」;2027-01-01 用户要求「待办旁边加个定时任务」「可以切换定时/待办」)。单放一个可观察对象,与 `TodoCapsuleOffer` 同一个理由
@MainActor
@Observable
final class ScheduleCapsuleOffer {
    /// 一行
    struct Entry: Identifiable, Equatable {
        /// 配置里的名字
        let id: String
        let title: String
        /// 时间表与此刻的状态:「每天 09:00 · 下次 …」
        let detail: String
        let isPaused: Bool
    }

    /// 空 = 胶囊不出
    private(set) var entries: [Entry] = []
    /// 点一下胶囊:打开面板的「定时」那一格,再点收起(组装根建好面板后接)
    @ObservationIgnored var toggle: @MainActor () -> Void = {}
    /// 去设置的「Webhook 与定时」页改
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
                             detail: [item.spec.summary, state].compactMap(\.self).joined(separator: " · "), isPaused: item.paused)
            }
    }
}

/// 面板「定时」那一格:一行一条,只看不改;底下一粒去设置(docs/design/todo-panel.md「定时」)
struct ScheduleTabList: View {
    let offer: ScheduleCapsuleOffer

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: TodoPanelMetrics.rowSpacing) {
                    ForEach(offer.entries) { row($0) }
                }
                .padding(.horizontal, TodoPanelMetrics.listInset)
                .padding(.bottom, TodoPanelMetrics.bottomInset)
            }
            .scrollFade()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Button(action: offer.manage) {
                Text("在设置中管理…")
                    .font(DesignTokens.Typography.label)
                    .padding(.horizontal, DesignTokens.Spacing.md)
                    .frame(height: TodoPanelMetrics.iconButtonSize)
                    .background(Capsule().fill(SurfaceColors.fill))
                    .contentShape(Capsule())
            }
            .buttonStyle(CapsuleButtonStyle())
            .foregroundStyle(SurfaceColors.text)
            .help("打开设置的「Webhook 与定时」页:改时间、暂停、删除")
            .padding(.horizontal, TodoPanelMetrics.listInset)
            .padding(.vertical, TodoPanelMetrics.bottomInset)
        }
        .onAppear { offer.refresh() }
    }

    /// 与待办的一行同一副骨架:行首图标、名字、下面一行小字
    private func row(_ entry: ScheduleCapsuleOffer.Entry) -> some View {
        HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
            Image(systemName: entry.isPaused ? "pause.circle" : "clock")
                .font(DesignTokens.Typography.iconMd)
                .foregroundStyle(SurfaceColors.secondaryText)
                .frame(width: TodoPanelMetrics.iconButtonSize, height: TodoPanelMetrics.iconButtonSize)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title).font(DesignTokens.Typography.body).lineLimit(1).help(entry.title)
                Text(entry.detail).font(DesignTokens.Typography.caption).foregroundStyle(SurfaceColors.secondaryText)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}
