import Combine
import Foundation
import StatusSurface
import SwiftUI

/// 模型下拉单里的一行
enum ModelMenuRow: Hashable {
    case model(ModelRef)
    case effort(String)
}

/// 输入卡片底排「模型与思考强度」的数据(docs/design/chat-window.md「输入卡片」)。
/// 模型设置由组装根在启动与存下时给;强度跟着设置项走(设置页、/effort、手机写的是同一个键)
@MainActor
final class ComposerModelInfo: ObservableObject {
    struct Section {
        let title: String
        let rows: [ModelMenuRow]
    }

    @Published private(set) var config = ModelConfig()
    @Published private(set) var effort: String
    /// 选了一个模型:存成决策模型(组装根接线)
    var pickModel: (ModelRef) -> Void = { _ in }
    /// 一个模型都没有时点开的地方(组装根接线)
    var openSettings: () -> Void = {}

    private let defaults: UserDefaults
    private var watching: AnyCancellable?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        effort = ModelPreferences.reasoningEffort(in: defaults)
        watching = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.rereadEffort() } }
    }

    func update(_ config: ModelConfig) { self.config = config }

    /// 现在的决策模型;nil = 没选
    var model: String? { config.decision.flatMap(config.entry)?.model.id }
    /// 思考强度的叫法;只有智谱认它,别家是 nil
    var effortTitle: String? { config.decisionUsesZhipu ? ComposerCommands.effortLabel(effort) : nil }

    /// 写全的一句(读屏念它)
    var summary: String {
        guard let model else { return "未选择模型" }
        return effortTitle.map { "\(model),思考强度\($0)" } ?? model
    }

    var hint: String {
        if rows.isEmpty { return "还没有模型。点开去设置里添加" }
        return model == nil ? "未选择模型。点开选一个" : "模型 \(summary)。点开切换"
    }

    /// 下拉单:一个供应商一段,最后是思考强度
    var sections: [Section] {
        let models = config.providers.filter { !$0.models.isEmpty }.map { provider in
            Section(title: provider.name, rows: provider.models.map { .model(ModelRef(provider: provider.id, model: $0.id)) })
        }
        return config.decisionUsesZhipu ? models + [Section(title: "思考强度", rows: ModelPreferences.effortLevels.map { .effort($0) })] : models
    }

    var rows: [ModelMenuRow] { sections.flatMap(\.rows) }

    func isCurrent(_ row: ModelMenuRow) -> Bool {
        switch row {
        case .model(let ref): ref == config.decision
        case .effort(let level): level == effort
        }
    }

    /// 选的就是现在这一行时什么都不做:重存一遍会重建客户端、重读钥匙串
    func pick(_ row: ModelMenuRow) {
        guard !isCurrent(row) else { return }
        switch row {
        case .model(let ref): pickModel(ref)
        case .effort(let level): defaults.set(level, forKey: ModelPreferences.effortKey)
        }
    }

    /// 任何设置项变了都会进来:没变就不写,免得白重画
    private func rereadEffort() {
        let next = ModelPreferences.reasoningEffort(in: defaults)
        if next != effort { effort = next }
    }
}

/// 底排的模型选择器:有字时不画图标,省下的宽度给模型名
struct ComposerModelSelector: View {
    @ObservedObject var info: ComposerModelInfo
    @Binding var isOpen: Bool

    var body: some View {
        SelectorButton(symbol: "cpu", title: info.model ?? "未选择模型", detail: info.effortTitle, keepsSymbol: false, isOpen: opening)
            .help(info.hint)
            .accessibilityLabel("模型")
            .accessibilityValue(info.summary)
    }

    /// 一个模型都没有就没有可选的:不出单子,直接去设置里加
    private var opening: Binding<Bool> {
        Binding { isOpen } set: { open in
            if open, info.rows.isEmpty { info.openSettings() } else { isOpen = open }
        }
    }
}

/// 模型的下拉单:外壳、位置与行同权限档那一张。上面按供应商列模型,下面是思考强度
struct ModelMenuList: View {
    @ObservedObject var info: ComposerModelInfo
    @Binding var highlighted: Int
    var maxHeight = ComposerPopup.maxHeight
    let pick: (Int) -> Void
    @State private var pointed = PointedRow<Int>()

    var body: some View {
        let rows = info.rows
        ComposerPopupShell(selection: highlighted, maxHeight: maxHeight, pointed: pointed) {
            ForEach(Array(info.sections.enumerated()), id: \.offset) { _, section in
                ComposerPopupTitle(section.title)
                ForEach(section.rows, id: \.self) { row in
                    let index = rows.firstIndex(of: row) ?? 0
                    SelectorMenuRow(index: index, isCurrent: info.isCurrent(row), highlighted: $highlighted, pointed: pointed) {
                        pick(index)
                    } label: {
                        Text(Self.title(row)).font(DesignTokens.Typography.body).foregroundStyle(.primary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
            }
        }
    }

    private static func title(_ row: ModelMenuRow) -> String {
        switch row {
        case .model(let ref): ref.model
        case .effort(let level): ComposerCommands.effortLabel(level)
        }
    }
}
