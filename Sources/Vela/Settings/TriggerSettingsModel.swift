import Combine
import Foundation

/// 「Webhook 与定时」页的数据(ADR-0035):最近一次读入口配置的结果(跟着文件变),与保存。
/// 页面只读它;写文件只经 `save`,别处没有第二个写入口
@MainActor
final class TriggerSettingsModel: ObservableObject {
    /// 最近一次读入口配置的结果;启动后还没读过就是「没有文件」
    @Published private(set) var load: TriggerConfigLoad
    /// 保存进行中(写文件、换给入口源)
    @Published private(set) var saving = false

    private let triggers: TriggerSources

    init(triggers: TriggerSources) {
        self.triggers = triggers
        load = TriggerConfigLoad(config: .empty, origin: .none, problems: [])
    }

    /// 组装根用:建好模型,并接到入口源的重载上。要在启动那一次 `report` 之前调——那一次的结果也经观察点进来
    static func live(triggers: TriggerSources) -> TriggerSettingsModel {
        let model = TriggerSettingsModel(triggers: triggers)
        triggers.onReloaded = { [weak model] load in
            Task { @MainActor [weak model] in model?.apply(load) }
        }
        return model
    }

    /// 现在生效的配置(文件没被采用时是上一份有效的)
    var config: TriggerConfig { load.config }

    /// 文件在、但没采用(写错了,或路由表接不住):页面把问题列出来
    var problems: [String] {
        load.origin == .previous ? load.problems : []
    }

    /// triggers.json 里还有几处密钥是明文
    var plaintextSecretCount: Int { load.origin == .file ? config.plaintextSecrets().count : 0 }

    /// 用户点了「存进钥匙串」:把明文的都搬进去
    func storeSecrets() async -> Result<TriggerConfigLoad, TriggerConfigSaveError> {
        await saving { [triggers] in await triggers.storeSecrets() }
    }

    /// 一个 Webhook 的密钥真值;读不出来带回原因
    func secret(of webhook: WebhookTrigger) -> Result<String, ConfigFileSaveError> {
        do {
            guard let secret = try triggers.secret(of: webhook) else {
                return .failure(.unwritable("钥匙串里没有「\(webhook.title ?? webhook.name)」的密钥,点「编辑」重新填一次"))
            }
            return .success(secret)
        } catch {
            return .failure(.unwritable(error.localizedDescription))
        }
    }

    /// 重载后换上(观察点转回主线程后调)
    func apply(_ load: TriggerConfigLoad) {
        self.load = load
    }

    /// 打开页面时对一遍,兜底:观察点接上之前发出去的那几次结果(测试、别的装法会这样)从这里补上
    func refresh() {
        if let latest = triggers.latestLoad() { load = latest }
    }

    /// 保存:写进了文件并换给了入口源才回 `.saved`,读回来的结果原样带出(写了却没采用的也在这里,页面照列问题);
    /// 没写成回 `.failure`,文件没动
    func save(_ config: TriggerConfig, storing names: Set<String> = []) async -> Result<TriggerConfigLoad, TriggerConfigSaveError> {
        await saving { [triggers] in await triggers.save(config, storing: names) }
    }

    private func saving(_ work: () async -> Result<TriggerConfigLoad, TriggerConfigSaveError>)
        async -> Result<TriggerConfigLoad, TriggerConfigSaveError> {
        saving = true
        defer { saving = false }
        let result = await work()
        if case .success(let load) = result { self.load = load }
        return result
    }
}
