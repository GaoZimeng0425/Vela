import Combine
import Foundation
import StatusSurface
import SwiftUI

/// 输入卡片底排那段「模型 · 思考强度」的数据(docs/design/chat-window.md「输入卡片」)。
/// 模型由组装根在启动与设置页存下时给;强度跟着设置项走(设置页、/effort、手机写的是同一个键)
@MainActor
final class ComposerModelInfo: ObservableObject {
    @Published private(set) var model: String?
    /// 决策模型是不是智谱:思考强度只有它认
    @Published private(set) var usesZhipu = false
    @Published private(set) var effort: String

    private let defaults: UserDefaults
    private var watching: AnyCancellable?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        effort = ModelPreferences.reasoningEffort(in: defaults)
        watching = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.rereadEffort() } }
    }

    func update(model: String?, usesZhipu: Bool) {
        self.model = model
        self.usesZhipu = usesZhipu
    }

    var text: String {
        guard let model else { return "未选择模型" }
        return usesZhipu ? "\(model) · \(ComposerCommands.effortLabel(effort))" : model
    }

    /// 悬停提示:全名与换法
    var hint: String {
        guard let model else { return "未选择模型。用 /model 换" }
        return usesZhipu
            ? "模型 \(model),思考强度\(ComposerCommands.effortLabel(effort))。用 /model、/effort 换"
            : "模型 \(model)。用 /model 换"
    }

    /// 任何设置项变了都会进来:没变就不写,免得白重画
    private func rereadEffort() {
        let next = ModelPreferences.reasoningEffort(in: defaults)
        if next != effort { effort = next }
    }
}

/// 只是显示,不是按钮:这一排能点的都有底,它没有。放不下时从中间截断
struct ComposerModelLabel: View {
    @ObservedObject var info: ComposerModelInfo

    var body: some View {
        Text(info.text)
            .font(DesignTokens.Typography.label)
            .foregroundStyle(SurfaceColors.secondaryTextOnGlass)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(info.hint)
    }
}
