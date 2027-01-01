import Foundation
import Observation
import Provider

/// 添加 / 编辑供应商弹窗里正在填的东西。请求只在 `fetch()` / `test(_:)` 里发:用户点按钮时;
/// 新加 Coding Plan 的,填好 key 停手片刻自动获取一次。没保存的 key 直接拿去用,不落盘
@MainActor
@Observable
final class ProviderDraft: Identifiable {
    enum FetchState: Equatable {
        case idle
        case loading
        case failed(String)
        case done(Int)
    }

    enum TestState: Equatable {
        case running
        case passed(seconds: Double)
        case failed(String)
    }

    let id: String
    let isNew: Bool
    var name: String
    var address: String { didSet { if address != oldValue { invalidate() } } }
    var key = "" { didSet { if key != oldValue { keyChanged() } } }
    var search = ""
    var manualName = ""
    /// 勾着的与候选的,按显示顺序
    private(set) var models: [ModelEntry]
    private(set) var checked: Set<String>
    private(set) var fetchState = FetchState.idle
    private(set) var tests: [String: TestState] = [:]
    /// 清掉了填好的 key 之类要说一声的事
    private(set) var notice: String?
    /// 填这条 key 时地址的来源;地址那时还没填对的,第一次确认时补上
    private var keyOrigin: String?
    /// 存着的 key 读过一次的结果,带上是哪个来源的:画界面时不读钥匙串
    private var stored: (origin: String?, has: Bool) = (nil, false)
    /// 地址或 key 一变就加一;路上的结果对不上就丢掉
    private var generation = 0
    private var tasks: [Task<Void, Never>] = []
    /// 等着自动获取模型的那一次;key 或地址又变了就作废
    private(set) var autoFetch: Task<Void, Never>?
    private let autoFetchDelay: Duration
    private let existing: ModelProvider?
    private let template: ProviderTemplate
    private let keys: ModelKeyResolver
    private let transport: OpenAICompatibleClient.Transporting
    private let fetching: ModelList.Fetching

    init(template: ProviderTemplate, existing: ModelProvider? = nil, keys: ModelKeyResolver,
         autoFetchDelay: Duration = .milliseconds(600),
         transport: @escaping OpenAICompatibleClient.Transporting = OpenAICompatibleClient.urlSessionTransport,
         fetching: @escaping ModelList.Fetching = { try await ModelList.urlSessionFetch($0) }) {
        id = existing?.id ?? UUID().uuidString
        isNew = existing == nil
        name = existing?.name ?? (template == .custom ? "" : template.name)
        address = existing?.address ?? template.address
        models = existing?.models ?? []
        checked = Set(existing?.models.map(\.id) ?? [])
        self.existing = existing
        self.template = template
        self.keys = keys
        self.autoFetchDelay = autoFetchDelay
        self.transport = transport
        self.fetching = fetching
        refreshStoredKey()
    }

    private var endpoint: ModelEndpoint? { try? ModelEndpoint.parse(address).get() }
    /// 地址指向哪个模板(改了地址就跟着换);认不出按打开时选的
    private var matched: ProviderTemplate { endpoint.flatMap(ProviderTemplate.matching) ?? template }
    var keyPage: URL? { matched.keyPage }
    var hasStoredKey: Bool { stored.has && stored.origin == endpoint?.origin }
    var needsKey: Bool { endpoint?.isLoopback != true }
    private var fetchesByItself: Bool { isNew && endpoint?.isCodingPlan == true }
    /// 有 key 可发(或本机不需要)
    var isReadyToFetch: Bool { endpoint != nil && (!needsKey || hasStoredKey || !typedKey.isEmpty) }
    private var typedKey: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// 只有搬家来的、来源没变的才继续用旧条目
    private var usesOriginKey: Bool {
        existing?.usesOriginKey == true && existing?.endpoint?.origin == endpoint?.origin
    }

    var addressProblem: String? {
        guard !address.isEmpty, case .failure(let problem) = ModelEndpoint.parse(address) else { return nil }
        return problem.description
    }

    /// 还差哪一步才能保存(nil = 可以了);不是错误,灰字写
    var nextStep: String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "给它起个名字" }
        if address.trimmingCharacters(in: .whitespaces).isEmpty { return "填接口地址" }
        if addressProblem != nil { return "改好接口地址" }
        if needsKey && !hasStoredKey && typedKey.isEmpty {
            guard models.isEmpty else { return "填 API key" }
            return fetchesByItself ? "填好 key,自动获取模型" : "填好 key,点「获取模型」"
        }
        if checked.isEmpty { return models.isEmpty ? "点「获取模型」,或手动添加模型名" : "勾上要用的模型" }
        return nil
    }

    var canSave: Bool { nextStep == nil }

    var visibleModels: [ModelEntry] {
        let needle = search.trimmingCharacters(in: .whitespaces)
        return needle.isEmpty ? models : models.filter { $0.id.localizedCaseInsensitiveContains(needle) }
    }

    /// 按下「保存」时的供应商
    var result: ModelProvider {
        ModelProvider(id: id, name: name.trimmingCharacters(in: .whitespaces),
                      address: address.trimmingCharacters(in: .whitespacesAndNewlines),
                      models: models.filter { checked.contains($0.id) },
                      usesOriginKey: usesOriginKey ? true : nil)
    }

    var fetchFailure: String? {
        if case .failed(let why) = fetchState { return why }
        return nil
    }

    /// 地址框失焦或回车
    func commitAddress() {
        guard keyStillMatches() else { return }
        refreshStoredKey()
    }

    /// 保存前核对一次;nil = 不存
    func prepareSave() -> (provider: ModelProvider, key: String)? {
        guard keyStillMatches(), canSave else { return nil }
        return (result, key)
    }

    func setChecked(_ id: String, _ on: Bool) {
        if on { checked.insert(id) } else { checked.remove(id) }
    }

    func update(_ entry: ModelEntry) {
        guard let index = models.firstIndex(where: { $0.id == entry.id }) else { return }
        if models[index].seesImages != entry.seesImages { tests[entry.id] = nil }
        models[index] = entry
    }

    func addManual() {
        let typed = manualName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { return }
        if !models.contains(where: { $0.id == typed }) {
            models.insert(ModelDefaults.entry(for: typed, template: matched), at: 0)
        }
        checked.insert(typed)
        manualName = ""
        search = ""
    }

    /// 按钮用:任务记着,弹窗关了就取消
    func startFetch() { tasks.append(Task { await fetch() }) }

    func startTest(_ modelID: String) { tasks.append(Task { await test(modelID) }) }

    func cancel() {
        tasks.forEach { $0.cancel() }
        tasks = []
        autoFetch?.cancel()
        generation += 1
    }

    func fetch() async {
        guard fetchState != .loading, keyStillMatches() else { return }
        do {
            let (endpoint, key) = try requestTarget()
            fetchState = .loading
            let started = generation
            do {
                let listed = try await ModelList.fetch(endpoint: endpoint, apiKey: key, using: fetching)
                guard started == generation else { return }
                merge(listed)
                fetchState = .done(listed.count)
            } catch {
                guard started == generation else { return }
                throw error
            }
        } catch {
            fetchState = .failed((error as? ModelListError)?.description ?? error.localizedDescription)
        }
    }

    func test(_ modelID: String) async {
        guard keyStillMatches(), tests[modelID] != .running,
              let entry = models.first(where: { $0.id == modelID }) else { return }
        do {
            let (endpoint, key) = try requestTarget()
            tests[modelID] = .running
            let started = generation
            let target = ModelTarget(endpoint: endpoint, key: key, model: modelID)
            let outcome = await ModelProbe.run(target, seesImages: entry.seesImages, transport: transport)
            // 地址、key 或「能看图」中途改过的,结果不算数
            guard started == generation,
                  models.first(where: { $0.id == modelID })?.seesImages == entry.seesImages else { return }
            switch outcome {
            case .passed(let seconds): tests[modelID] = .passed(seconds: seconds)
            case .failed(let why): tests[modelID] = .failed(why)
            }
        } catch {
            tests[modelID] = .failed(error.localizedDescription)
        }
    }

    private struct Problem: LocalizedError {
        let errorDescription: String?
    }

    /// 发请求用的地址与 key:填了的优先,否则用存着的
    private func requestTarget() throws -> (ModelEndpoint, String) {
        let parsed: ModelEndpoint
        switch ModelEndpoint.parse(address) {
        case .success(let endpoint): parsed = endpoint
        case .failure(let problem): throw Problem(errorDescription: problem.description)
        }
        if !typedKey.isEmpty { return (parsed, try ModelKeyStore.validated(key)) }
        if let stored = keys.resolve(parsed, provider: usesOriginKey ? nil : id).key { return (parsed, stored) }
        guard parsed.isLoopback else { throw Problem(errorDescription: "先填 API key") }
        return (parsed, "")
    }

    private func refreshStoredKey() {
        guard let endpoint else { return }
        stored = (endpoint.origin, keys.resolve(endpoint, provider: usesOriginKey ? nil : id).key != nil)
    }

    private func keyChanged() {
        keyOrigin = typedKey.isEmpty ? nil : endpoint?.origin
        if !typedKey.isEmpty { notice = nil }
        invalidate()
        guard fetchesByItself, !typedKey.isEmpty, models.isEmpty else { return }
        autoFetch = Task { [weak self, autoFetchDelay] in
            try? await Task.sleep(for: autoFetchDelay)
            guard !Task.isCancelled, let self, fetchState == .idle else { return }
            await fetch()
        }
    }

    /// 填好的 key 只发给填它时的那个来源;对不上就清掉
    private func keyStillMatches() -> Bool {
        guard !typedKey.isEmpty, let origin = endpoint?.origin else { return true }
        guard let bound = keyOrigin else {
            keyOrigin = origin
            return true
        }
        guard bound != origin else { return true }
        key = ""
        notice = "地址换了,重新填 key"
        return false
    }

    private func invalidate() {
        autoFetch?.cancel()
        generation += 1
        fetchState = .idle
        tests = [:]
        models = models.filter { checked.contains($0.id) }
    }

    /// 勾着的保留原样排前面,其余换成这次拿到的。新加的、一个都没勾,就替用户勾上模板里推荐的
    private func merge(_ listed: [ListedModel]) {
        let kept = models.filter { checked.contains($0.id) }
        let fresh = listed.filter { !checked.contains($0.id) }
            .map { ModelDefaults.entry(for: $0.id, listed: $0, template: matched) }
        let picks = isNew && kept.isEmpty ? matched.preselected.compactMap { id in fresh.first { $0.id == id } } : []
        checked.formUnion(picks.map(\.id))
        models = kept + picks + fresh.filter { !picks.contains($0) }
    }
}
