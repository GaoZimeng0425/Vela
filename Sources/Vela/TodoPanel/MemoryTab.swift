import AppKit
import Memory
import Observation
import Session
import StatusSurface
import SwiftUI

/// 面板「记忆」那一格的数据(ADR-0068;2027-01-01 用户要求「"定时"胶囊旁边可以加一个胶囊」):
/// 长期记忆的两个文件、各主题页、每天一篇。只读,改走「打开文件」或对 Vela 说
@MainActor
@Observable
final class MemoryPanelModel {
    struct Item: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let detail: String
        /// 正文(Markdown);空 = 还没写过
        let text: String
        let url: URL
    }

    struct Book: Equatable, Sendable {
        var longTerm: [Item] = []
        var pages: [Item] = []
        /// 新的在前
        var days: [Item] = []
    }

    private(set) var book = Book()
    private var selectedID: String?
    /// 点一下胶囊:打开面板的「记忆」那一格,再点收起(组装根建好面板后接)
    @ObservationIgnored var toggle: @MainActor () -> Void = {}
    @ObservationIgnored private let store: MemoryStore
    @ObservationIgnored private let longTerm: LongTermMemory
    @ObservationIgnored private(set) var reading: Task<Void, Never>?
    /// 开着这一格时盯着两个文件:说了「记住……」、在编辑器里存了,当场跟上
    @ObservationIgnored private var watcher: ConfigFileWatcher?

    init(store: MemoryStore, longTerm: LongTermMemory) {
        self.store = store
        self.longTerm = longTerm
    }

    /// 右边显示的那一条:没点过、或点过的那条没了,就是第一条
    var selected: Item? {
        let all = book.longTerm + book.pages + book.days
        return all.first { $0.id == selectedID } ?? all.first
    }

    func appear() {
        refresh()
        let watcher = ConfigFileWatcher(files: LongTermFile.allCases.map(longTerm.url(of:))) { [weak self] in
            Task { @MainActor in self?.refresh() }
        }
        watcher.start()
        self.watcher = watcher
    }

    func disappear() {
        watcher?.stop()
        watcher = nil
    }

    /// 点一行:换过去,顺便重读(主题页、小结在别处改过的也跟上)
    func select(_ item: Item) {
        selectedID = item.id
        refresh()
    }

    /// 后台重读一遍(开着、点一行、文件变了、梦境做完时)
    func refresh() {
        reading?.cancel()
        reading = Task { [weak self, store, longTerm] in
            let latest = await Task.detached(priority: .userInitiated) { Self.read(store: store, longTerm: longTerm) }.value
            guard let self, !Task.isCancelled, book != latest else { return }
            book = latest
        }
    }

    func open(_ item: Item) {
        // 长期记忆的文件可能还没有:先建一份空的
        for file in LongTermFile.allCases where longTerm.url(of: file) == item.url {
            do { try longTerm.createIfMissing(file) } catch { DebugLog.write("\(file.rawValue) 建不出来:\(error)") }
        }
        Reveal.open(item.url)
    }

    nonisolated static func read(store: MemoryStore, longTerm: LongTermMemory) -> Book {
        let draft = Result { try longTerm.draft() }
        let files = LongTermFile.allCases.map { file in
            let id = "file/" + file.rawValue, url = longTerm.url(of: file)
            switch draft {
            case .success(let draft):
                let entries = draft.entries(of: file)
                return Item(id: id, title: file.rawValue, detail: "\(file.title) · \(entries.count) 条",
                            text: entries.isEmpty ? "" : draft.texts[file] ?? "", url: url)
            case .failure(let error):
                return Item(id: id, title: file.rawValue, detail: file.title, text: "读不出来:\(error.localizedDescription)", url: url)
            }
        }
        let entries = store.entries()
        let pages = entries.filter { $0.kind == .page }.sorted { $0.date > $1.date }.map {
            Item(id: "page/" + $0.id, title: $0.id, detail: $0.line, text: $0.body, url: longTerm.url(ofPage: $0.id))
        }
        let days = entries.filter { $0.kind == .day }.sorted { $0.id > $1.id }.map {
            Item(id: "day/" + $0.id, title: $0.id, detail: $0.line, text: $0.body, url: store.url(ofDay: $0.id))
        }
        return Book(longTerm: files, pages: pages, days: days)
    }
}

/// 面板「记忆」那一格:左边一列挑,右边读(docs/design/todo-panel.md「记忆」)
struct MemoryTab: View {
    let model: MemoryPanelModel

    private static let listWidth: CGFloat = 200

    var body: some View {
        HStack(alignment: .top, spacing: DesignTokens.Spacing.md) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    section("长期记忆", model.book.longTerm)
                    section("主题页", model.book.pages, empty: "还没有。每晚的梦境会把接着聊的事收成一页。")
                    section("每天的小结", model.book.days, empty: "还没有。发 /dream 马上整理一次。")
                }
                .padding(.bottom, TodoPanelMetrics.bottomInset)
            }
            .scrollFade()
            .frame(width: Self.listWidth)
            if let item = model.selected { reader(item) }
        }
        .padding(.horizontal, TodoPanelMetrics.listInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { model.appear() }
        .onDisappear { model.disappear() }
    }

    @ViewBuilder
    private func section(_ title: String, _ items: [MemoryPanelModel.Item], empty: String = "") -> some View {
        Text(title)
            .font(DesignTokens.Typography.label)
            .foregroundStyle(SurfaceColors.secondaryText)
            .padding(.horizontal, DesignTokens.Spacing.sm)
            .padding(.top, DesignTokens.Spacing.sm)
            .accessibilityAddTraits(.isHeader)
        if items.isEmpty {
            Text(empty)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(SurfaceColors.secondaryText)
                .padding(.horizontal, DesignTokens.Spacing.sm)
        }
        ForEach(items) { row($0) }
    }

    private func row(_ item: MemoryPanelModel.Item) -> some View {
        let isSelected = item.id == model.selected?.id
        return Button { model.select(item) } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(DesignTokens.Typography.body).foregroundStyle(SurfaceColors.text)
                Text(item.detail).font(DesignTokens.Typography.caption).foregroundStyle(SurfaceColors.secondaryText)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DesignTokens.Spacing.sm)
            .padding(.vertical, DesignTokens.Spacing.xs)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowButtonStyle(isOn: isSelected))
        .help("\(item.title)\n\(item.detail)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func reader(_ item: MemoryPanelModel.Item) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if item.text.isEmpty {
                EmptyStateCard(icon: "brain.head.profile", text: "还没有内容。对 Vela 说「记住……」就会出现在这里,每晚的梦境也会往里加。")
            } else {
                ScrollView {
                    ReplyMarkdown(text: item.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.bottom, TodoPanelMetrics.bottomInset)
                }
                .scrollFade()
                .id(item.id) // 换一条从头读起
            }
            Button { model.open(item) } label: {
                Text("打开文件")
                    .font(DesignTokens.Typography.label)
                    .padding(.horizontal, DesignTokens.Spacing.md)
                    .frame(height: TodoPanelMetrics.iconButtonSize)
                    .contentShape(Capsule())
            }
            .buttonStyle(CapsuleButtonStyle(fill: SurfaceColors.fill))
            .foregroundStyle(SurfaceColors.text)
            .help("用默认的编辑器打开来改,存下就生效")
            .padding(.vertical, TodoPanelMetrics.bottomInset)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
