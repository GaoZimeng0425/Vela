import Combine
import Foundation

/// 「Webhook 与定时」页的数据(ADR-0035):最近一次读入口配置的结果(跟着文件变),与保存。
/// 页面只读它;写文件只经 `save`,别处没有第二个写入口
@MainActor
final class TriggerSettingsModel: ObservableObject {
    /// 最近一次读入口配置的结果;启动后还没读过就是「没有文件」
    @Published private(set) var load: TriggerConfigLoad {
        didSet { if load != oldValue { failures = [] } }
    }

    /// 保存进行中(写文件、换给入口源)
    @Published private(set) var saving = false
    /// 上一次删除、存进钥匙串、拷贝密钥没做成的原因;入口配置换了一份就清掉
    @Published private(set) var failures: [String] = []

    /// 路由表停用:配置根本没读进来,页面上的空不是真的空
    @Published private(set) var routesDisabled = false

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

    /// 用户点了「存进钥匙串」:把明文的都搬进去;没搬成的原因留在页面上
    func storeSecrets() async {
        let result = await saving { [triggers] in await triggers.storeSecrets() }
        guard case .failure(let error) = result else { return }
        // 动手前现读过文件,读到的可能已经不是页面上那一份:先换上,再写原因(对一遍会清掉原因)
        refresh()
        report(failure: error)
    }

    /// 没做成:原因留在页面上(这几件没有弹窗可放),文件没动
    func report(failure error: ConfigFileSaveError) {
        failures = error.texts
    }

    /// 一个 Webhook 的密钥真值;读不出来带回原因
    func secret(of webhook: WebhookTrigger) -> Result<String, ConfigFileSaveError> {
        do {
            guard let secret = try triggers.secret(of: webhook) else {
                return .failure(.unwritable("钥匙串里没有「\(webhook.title ?? webhook.name)」的密钥,点「编辑…」重新填一次"))
            }
            return .success(secret)
        } catch {
            return .failure(.unwritable(error.localizedDescription))
        }
    }

    /// 重载后换上(观察点转回主线程后调)
    func apply(_ load: TriggerConfigLoad) {
        self.load = load
        rereadRoutes()
    }

    private func rereadRoutes() {
        routesDisabled = [.invalid, .missing].contains(triggers.reloader.routes.lastLoad?.origin)
    }

    /// 打开页面时对一遍,兜底:观察点接上之前发出去的那几次结果(测试、别的装法会这样)从这里补上;
    /// 上一次打开时留下的原因不带过来
    func refresh() {
        failures = []
        rereadRoutes()
        if let latest = triggers.latestLoad() { load = latest }
    }

    /// 定时表单「由谁跑」下拉的选项与现状
    func scheduleRunners() async -> ScheduleRunners { await triggers.scheduleRunners() }

    /// 保存:写进了文件并换给了入口源才回 `.success`,读回来的结果原样带出(写了却没采用的也在这里,页面照列问题);
    /// 没写成回 `.failure`,文件没动。`change` 改的是保存这一刻文件里的内容(见 `TriggerSources.save`)
    func save(storing names: Set<String> = [], assigning assignment: ScheduleAssignment? = nil,
              _ change: @escaping @Sendable (TriggerConfig) -> TriggerConfig)
        async -> Result<TriggerConfigLoad, TriggerConfigSaveError> {
        await saving { [triggers] in await triggers.save(storing: names, assigning: assignment, change) }
    }

    /// 整份换掉文件里的内容
    func save(_ config: TriggerConfig, storing names: Set<String> = []) async -> Result<TriggerConfigLoad, TriggerConfigSaveError> {
        await save(storing: names) { _ in config }
    }

    /// 各定时项处理到哪了
    var history: [String: ScheduleHistory] { triggers.scheduleSnapshot().history }

    /// 文件没被采用时手里是上一份:一键的暂停 / 继续与面板上的改动不写回去,免得盖掉用户正在改的
    var canEditInPlace: Bool { load.origin != .previous }

    /// 不经弹窗的改动(设置页、面板的「定时」那一格):没做成把原因留在页面上
    func saveInPlace(_ change: @escaping @Sendable (TriggerConfig) -> TriggerConfig) {
        Task {
            if case .failure(let error) = await save(change) { report(failure: error) }
        }
    }

    /// 暂停 / 继续一条定时,内置的梦境也行
    func togglePause(_ name: String) {
        guard let paused = config.allSchedules.first(where: { $0.name == name })?.paused else { return }
        saveInPlace { current in
            var config = current
            if name == ScheduleTrigger.dreamName { config.dream.paused = !paused }
            if let index = config.schedules.firstIndex(where: { $0.name == name }) { config.schedules[index].paused = !paused }
            return config
        }
    }

    /// 删一条定时:按保存那一刻文件里的算,不按按下「删除」那一刻的
    func removeSchedule(_ name: String) {
        saveInPlace { current in
            var config = current
            config.schedules.removeAll { $0.name == name }
            return config
        }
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
