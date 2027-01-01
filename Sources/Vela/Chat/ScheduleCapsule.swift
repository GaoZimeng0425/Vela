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
    private let snapshot: @MainActor () -> ScheduleSnapshot

    init(snapshot: @escaping @MainActor () -> ScheduleSnapshot) {
        self.snapshot = snapshot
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

/// 面板「定时」那一格(docs/design/todo-panel.md「定时」):一行一条,点行首图标暂停或继续,点这一行改,右键里删,底下一粒新建。
/// 表单与写文件同设置的「Webhook 与定时」页是同一套(2027-01-01 用户问「为什么定时任务不能在这个 panel 上修改」)
struct ScheduleTabList: View {
    let offer: ScheduleCapsuleOffer
    @ObservedObject var model: TriggerSettingsModel

    /// 开着的表单;`existing` 是 nil = 新建
    private struct Editing: Identifiable {
        let existing: ScheduleTrigger?
        var id: String { existing?.name ?? "" }
    }

    @State private var editing: Editing?
    /// 等用户确认删除的那一条
    @State private var removal: ScheduleCapsuleOffer.Entry?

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
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                if !model.canEditInPlace {
                    Warning("triggers.json 写错了,没有采用,这里先不能改。改好文件,或去设置的「Webhook 与定时」页看是哪里错。")
                }
                ForEach(model.failures, id: \.self) { Warning($0) }
                addButton
            }
            .padding(.horizontal, TodoPanelMetrics.listInset)
            .padding(.vertical, TodoPanelMetrics.bottomInset)
        }
        .disabled(!model.canEditInPlace)
        .onAppear {
            offer.refresh()
            model.refresh()
        }
        .sheet(item: $editing) { ScheduleEditor(model: model, existing: $0.existing) }
        .confirmationDialog(removal.map { "删除定时项「\($0.title)」?" } ?? "",
                            isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
                            titleVisibility: .visible, presenting: removal) { entry in
            Button("删除", role: .destructive) { model.removeSchedule(entry.id) }
        }
    }

    private var addButton: some View {
        Button { editing = Editing(existing: nil) } label: {
            Text("添加定时…")
                .font(DesignTokens.Typography.label)
                .padding(.horizontal, DesignTokens.Spacing.md)
                .frame(height: TodoPanelMetrics.iconButtonSize)
                .contentShape(Capsule())
        }
        .buttonStyle(CapsuleButtonStyle(fill: SurfaceColors.fill))
        .foregroundStyle(SurfaceColors.text)
    }

    /// 与待办的一行同一副骨架:行首图标按钮、名字、下面一行小字
    private func row(_ entry: ScheduleCapsuleOffer.Entry) -> some View {
        let pauseLabel = entry.isPaused ? "继续" : "暂停"
        return HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
            Button { model.togglePause(entry.id) } label: {
                Image(systemName: entry.isPaused ? "pause.circle" : "clock")
                    .font(DesignTokens.Typography.iconMd)
                    .frame(width: TodoPanelMetrics.iconButtonSize, height: TodoPanelMetrics.iconButtonSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(CapsuleButtonStyle())
            .foregroundStyle(SurfaceColors.secondaryText)
            .help(pauseLabel)
            .accessibilityLabel("\(pauseLabel)「\(entry.title)」")
            Button { edit(entry) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.title).font(DesignTokens.Typography.body).lineLimit(1)
                    Text(entry.detail).font(DesignTokens.Typography.caption).foregroundStyle(SurfaceColors.secondaryText)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("点一下改「\(entry.title)」")
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button("编辑…") { edit(entry) }
            Button(pauseLabel) { model.togglePause(entry.id) }
            if entry.id != ScheduleTrigger.dreamName { // 内置的不能删
                Divider()
                Button("删除…", role: .destructive) { removal = entry }
            }
        }
    }

    private func edit(_ entry: ScheduleCapsuleOffer.Entry) {
        guard let existing = model.config.allSchedules.first(where: { $0.name == entry.id }) else { return }
        editing = Editing(existing: existing)
    }
}
