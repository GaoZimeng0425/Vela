import Combine
import Foundation
import StatusSurface
import SwiftUI

/// 模型下拉单里的一行:不分供应商,平铺成列
struct ModelMenuItem: Hashable {
    let ref: ModelRef
    let seesImages: Bool
    /// 它属于哪个供应商:搜索时也按它对
    let provider: String
    /// 同名的模型不止一个:行上写出供应商名,分得开
    let isAmbiguous: Bool

    /// 读屏念的一句:模型名,后面跟标记与(同名的才有)供应商
    var accessibilityLabel: String {
        [ref.model, seesImages ? "视觉" : nil, isAmbiguous ? provider : nil].compactMap { $0 }.joined(separator: ",")
    }
}

/// 输入卡片底排「模型与思考强度」的数据(docs/design/chat-window.md「输入卡片」)。
/// 模型设置由组装根在启动与存下时给;强度跟着设置项走(设置页、/effort、手机写的是同一个键)
@MainActor
final class ComposerModelInfo: ObservableObject {
    @Published private(set) var config = ModelConfig()
    /// 全部模型平铺(次序同设置页),`config` 一到就重算
    @Published private(set) var models: [ModelMenuItem] = []
    @Published private(set) var effort: String
    /// 主 Agent 现在用的模型与强度里,配置写死的那几项(nil = 跟全局)
    @Published private(set) var pinned = AgentModelChoice()
    private var global = ModelConfig()
    private var mainWatch: AnyCancellable?
    /// 下拉单搜索框里的字;空 = 全列
    @Published var query = ""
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

    /// `main`:主 Agent 的模型与强度。界面照它实际用的显示
    func update(_ config: ModelConfig, main: AgentModelChoice = AgentModelChoice()) {
        global = config
        pinned = main
        var shown = config.choosing(main.model)
        // 指的那个认不出:请求发不出去,不能拿全局那个的名字顶上
        if case .failure = main.model.map(config.resolve(reference:)) { shown.decision = nil }
        self.config = shown
        models = Self.flatten(config.providers)
        rereadEffort()
    }

    /// 接到现用模型上:设置存下、main.json 重载、对话里临时改,都照 `runtime` 现在的值重显。
    /// 主 Agent 写死了模型时,在这里选只盖住它,否则交给 `select` 改全局
    func follow(_ runtime: ModelRuntime, select: @escaping (ModelRef) -> Void, changed: @escaping () -> Void = {}) {
        update(runtime.config, main: runtime.mainChoice)
        pickModel = { ref in
            if !runtime.overrideMainModel(ref) { select(ref) }
        }
        mainWatch = NotificationCenter.default.publisher(for: ModelRuntime.mainChoiceChanged, object: runtime)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.update(runtime.config, main: runtime.mainChoice)
                    changed()
                }
            }
    }

    /// 现在的决策模型;nil = 没选。main.json 指的认不出时照原样写它指的名字
    var model: String? { config.decision.flatMap(config.entry)?.model.id ?? pinned.model }
    private var isUnresolved: Bool { config.decision == nil && pinned.model != nil }
    /// 思考强度的叫法;只有智谱认它,别家是 nil
    var effortTitle: String? { config.decisionUsesZhipu ? ComposerCommands.effortLabel(effort) : nil }
    /// 单子底下出不出思考强度:只有智谱认它
    var showsEffort: Bool { config.decisionUsesZhipu }

    /// 写全的一句(读屏念它)
    var summary: String {
        guard let model else { return "未选择模型" }
        return effortTitle.map { "\(model),思考强度\($0)" } ?? model
    }

    var hint: String {
        if models.isEmpty { return "还没有模型。点开去设置里添加" }
        if isUnresolved { return "main.json 指的模型「\(summary)」用不了,发不出请求。点开换一个" }
        return model == nil ? "未选择模型。点开选一个" : "模型 \(summary)。点开切换"
    }

    /// 单子里此刻列出的行:照搜索框里的字过滤,对模型名与供应商名,不分大小写
    var rows: [ModelMenuItem] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return models }
        return models.filter { $0.ref.model.lowercased().contains(needle) || $0.provider.lowercased().contains(needle) }
    }

    /// 各供应商的模型接着排;同一个名字在几家都有时,那几行写出来才分得开
    static func flatten(_ providers: [ModelProvider]) -> [ModelMenuItem] {
        let counts = Dictionary(grouping: providers.flatMap(\.models), by: \.id).mapValues(\.count)
        return providers.flatMap { provider in
            provider.models.map { entry in
                ModelMenuItem(ref: ModelRef(provider: provider.id, model: entry.id), seesImages: entry.seesImages,
                              provider: provider.name, isAmbiguous: counts[entry.id, default: 0] > 1)
            }
        }
    }

    func isCurrent(_ item: ModelMenuItem) -> Bool { item.ref == config.decision }

    /// 选的就是现在这一行时什么都不做:重存一遍会重建客户端、重读钥匙串
    func pick(_ item: ModelMenuItem) {
        guard !isCurrent(item) else { return }
        pickModel(item.ref)
    }

    // MARK: 思考强度

    /// 现在在第几档(0 起)
    var effortIndex: Int { ModelPreferences.effortLevels.firstIndex(of: effort) ?? 0 }

    func setEffort(_ level: String) {
        guard level != effort else { return }
        effort = level // 先改下来:连着步进时下一步从新的算,不等 UserDefaults 的通知
        ModelPreferences.chooseEffort(level, in: defaults)
    }

    /// 左右键与读屏的增减:到头不动
    func stepEffort(by delta: Int) {
        let next = min(max(effortIndex + delta, 0), ModelPreferences.effortLevels.count - 1)
        setEffort(ModelPreferences.effortLevels[next])
    }

    /// 任何设置项变了都会进来:没变就不写,免得白重画
    private func rereadEffort() {
        let next = pinned.effort ?? ModelPreferences.reasoningEffort(in: defaults)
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
            if open, info.models.isEmpty { info.openSettings() } else { isOpen = open }
        }
    }
}
