import Combine
import Foundation

/// 「添加仓库」弹窗的数据:一格地址,拉取能取消,失败时地址留着
@MainActor
final class AddRepositoryForm: ObservableObject {
    @Published var address = "" {
        didSet { if address != oldValue { failure = nil } }
    }

    @Published private(set) var isPulling = false
    @Published private(set) var failure: String?
    /// 加成了:弹窗换成列出结果
    @Published private(set) var added: PluginRepositoryChange?

    private let model: PluginSettingsModel
    private var pull: Task<Void, Never>?

    init(model: PluginSettingsModel) {
        self.model = model
    }

    private var trimmed: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }

    var canSubmit: Bool { !trimmed.isEmpty && !isPulling }

    func submit() {
        guard canSubmit else { return }
        isPulling = true
        failure = nil
        let address = trimmed
        pull = Task {
            let result = await model.plugins.add(address)
            await model.refresh()
            // 取消了的:回话晚到也不理,加没加成看列表
            guard !Task.isCancelled else { return }
            isPulling = false
            switch result {
            case .success(let change): added = change
            case .failure(let error): failure = error.message
            }
        }
    }

    func cancel() {
        pull?.cancel()
        isPulling = false
    }

    /// 测试用:等这次拉取收尾
    func settled() async {
        await pull?.value
    }
}
