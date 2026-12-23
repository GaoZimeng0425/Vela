import Foundation
import Observation
import Provider

/// 添加 / 编辑供应商弹窗里正在填的东西。请求只在 `fetch()` / `test(_:)`(用户点按钮)里发;
/// 没保存的 key 直接拿去用,不落盘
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
    var address: String
    var key = ""
    var search = ""
    var manualName = ""
    /// 勾着的与候选的,按显示顺序
    private(set) var models: [ModelEntry]
    private(set) var checked: Set<String>
    private(set) var fetchState = FetchState.idle
    private(set) var tests: [String: TestState] = [:]
    private let template: ProviderTemplate
    private let keys: ModelKeyResolver
    private let transport: OpenAICompatibleClient.Transporting
    private let fetching: ModelList.Fetching

    init(template: ProviderTemplate, existing: ModelProvider? = nil, keys: ModelKeyResolver,
         transport: @escaping OpenAICompatibleClient.Transporting = OpenAICompatibleClient.urlSessionTransport,
         fetching: @escaping ModelList.Fetching = { try await ModelList.urlSessionFetch($0) }) {
        id = existing?.id ?? UUID().uuidString
        isNew = existing == nil
        name = existing?.name ?? (template == .custom ? "" : template.name)
        address = existing?.address ?? template.address
        models = existing?.models ?? []
        checked = Set(existing?.models.map(\.id) ?? [])
        self.template = template
        self.keys = keys
        self.transport = transport
        self.fetching = fetching
    }

    private var endpoint: ModelEndpoint? { try? ModelEndpoint.parse(address).get() }
    /// 地址指向哪个模板(改了地址就跟着换);认不出按打开时选的
    private var matched: ProviderTemplate { endpoint.flatMap(ProviderTemplate.matching) ?? template }
    var keyPage: URL? { matched.keyPage }
    var hasStoredKey: Bool { endpoint.map { keys.resolve($0).key != nil } ?? false }
    var needsKey: Bool { endpoint?.isLoopback != true }

    var addressProblem: String? {
        guard !address.isEmpty, case .failure(let problem) = ModelEndpoint.parse(address) else { return nil }
        return problem.description
    }

    var problems: [String] {
        var problems: [String] = []
        if name.trimmingCharacters(in: .whitespaces).isEmpty { problems.append("给它起个名字") }
        if address.trimmingCharacters(in: .whitespaces).isEmpty { problems.append("填接口地址") }
        if let addressProblem { problems.append(addressProblem) }
        if checked.isEmpty { problems.append("至少勾一个模型") }
        return problems
    }

    var visibleModels: [ModelEntry] {
        let needle = search.trimmingCharacters(in: .whitespaces)
        return needle.isEmpty ? models : models.filter { $0.id.localizedCaseInsensitiveContains(needle) }
    }

    /// 按下「保存」时的供应商
    var result: ModelProvider {
        ModelProvider(id: id, name: name.trimmingCharacters(in: .whitespaces),
                      address: address.trimmingCharacters(in: .whitespacesAndNewlines),
                      models: models.filter { checked.contains($0.id) })
    }

    var fetchFailure: String? {
        if case .failed(let why) = fetchState { return why }
        return nil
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

    func fetch() async {
        guard fetchState != .loading else { return }
        do {
            let (endpoint, key) = try requestTarget()
            fetchState = .loading
            let listed = try await ModelList.fetch(endpoint: endpoint, apiKey: key, using: fetching)
            merge(listed)
            fetchState = .done(listed.count)
        } catch {
            fetchState = .failed((error as? ModelListError)?.description ?? error.localizedDescription)
        }
    }

    func test(_ modelID: String) async {
        guard let entry = models.first(where: { $0.id == modelID }), tests[modelID] != .running else { return }
        do {
            let (endpoint, key) = try requestTarget()
            tests[modelID] = .running
            let target = ModelTarget(endpoint: endpoint, key: key, model: modelID)
            switch await ModelProbe.run(target, seesImages: entry.seesImages, transport: transport) {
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

    /// 发请求用的地址与 key:填了的优先,否则用这个来源存着的
    private func requestTarget() throws -> (ModelEndpoint, String) {
        let parsed: ModelEndpoint
        switch ModelEndpoint.parse(address) {
        case .success(let endpoint): parsed = endpoint
        case .failure(let problem): throw Problem(errorDescription: problem.description)
        }
        if !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (parsed, try ModelKeyStore.validated(key))
        }
        if let stored = keys.resolve(parsed).key { return (parsed, stored) }
        guard parsed.isLoopback else { throw Problem(errorDescription: "先填 API key") }
        return (parsed, "")
    }

    /// 勾着的保留原样排前面,其余换成这次拿到的
    private func merge(_ listed: [ListedModel]) {
        let kept = models.filter { checked.contains($0.id) }
        let fresh = listed.filter { !checked.contains($0.id) }
            .map { ModelDefaults.entry(for: $0.id, listed: $0, template: matched) }
        models = kept + fresh
    }
}
