import CryptoKit
import EventCore
import Foundation

/// /events 入口(插件设计接口第 2 节、d.1):插件的 `services` 进程在这里报事、领动作、回结果。
/// 报事交给 EventHub,领与回交给动作表(`PluginActionExchange`);监听、时限与名额在 `LocalHTTPIntake`。
///
/// 安全:只绑 127.0.0.1、端口由系统挑(不和 Webhook 共用:隧道转得到那一个);Host 只认本机;
/// 每个进程一把 32 字节随机令牌,只在内存里记它的哈希;来源只看令牌,正文里自报的名字不看。
final class PluginEventSource: @unchecked Sendable {
    static let defaultInstruction = "判断要不要告诉我:要紧的用一两句话说清,不要紧的不用打扰。"
    /// GET 没有动作时挂多久回 204
    static let pollWait: Duration = .seconds(25)
    /// 动作表自己按 `pollWait` 收尾;入口多等这么多秒还没结果就回 204
    private static let holdMargin: TimeInterval = 5
    /// 没认出令牌的连接至多几条、读头限几秒;认出的每把令牌至多几条
    private static let unidentifiedSlots = 32
    static let identifyTimeout: TimeInterval = 2
    private static let slotsPerToken = 4
    /// 一个插件没处理完的报事至多几条;全部插件加起来的上限放宽,一个堵着时别的还有地方
    private static let pendingPerPlugin = 8
    private static let pendingTotal = 64

    private let intake: LocalHTTPIntake
    private let exchange: any PluginActionExchange
    private let wait: Duration
    private let now: @Sendable () -> Date
    private let instruction: @Sendable (String) -> String
    private let presence: @Sendable (PluginPresence) -> Void
    private let deliver: @Sendable (SourceEvent) async -> IntakeOutcome
    // 以下只在 intake 的队列上读写
    /// 令牌哈希 → 进程
    private var grants: [String: PluginProcessID] = [:]
    /// 插件名 → 限速:所有 POST 一层,报事一层
    private var posts: [String: PluginRateLimit] = [:]
    private var reports: [String: PluginRateLimit] = [:]

    /// instruction:用户给某个插件写的「报来的事怎么处理」。presence、instruction 在入口的队列上同步调,不做重活。
    /// deliver:交给 hub(组装根传 `{ await hub.submit($0, from: 插件节点) }`)
    init(exchange: any PluginActionExchange, readTimeout: TimeInterval = 10,
         identifyTimeout: TimeInterval = PluginEventSource.identifyTimeout, handOverTimeout: TimeInterval = 30,
         pollWait: Duration = PluginEventSource.pollWait, now: @escaping @Sendable () -> Date = Date.init,
         instruction: @escaping @Sendable (String) -> String = { _ in PluginEventSource.defaultInstruction },
         presence: @escaping @Sendable (PluginPresence) -> Void = { _ in },
         deliver: @escaping @Sendable (SourceEvent) async -> IntakeOutcome) {
        let slots = LocalHTTPIntake.Slots(unidentified: Self.unidentifiedSlots, identifyTimeout: identifyTimeout,
                                          perOwner: Self.slotsPerToken)
        intake = LocalHTTPIntake(label: "vela.plugin-events", readTimeout: readTimeout, handOverTimeout: handOverTimeout,
                                 slots: slots, maxPending: Self.pendingTotal, perLane: Self.pendingPerPlugin)
        self.exchange = exchange
        wait = pollWait
        self.now = now
        self.instruction = instruction
        self.presence = presence
        self.deliver = deliver
    }

    /// 监听 127.0.0.1:port(0 = 由系统挑);返回实际端口。内部 queue.sync:不可在主线程上调
    func start(port: UInt16, onFailed: (@Sendable () -> Void)? = nil) async throws -> UInt16 {
        try await intake.start(port: port, router: { [weak self] head in
            self?.route(head) ?? .reply(.unavailable)
        }, onFailed: onFailed)
    }

    func stop() {
        intake.stop()
    }

    /// 给一个进程发新令牌;它原来那把当场作废。内部 queue.sync
    func issueToken(for process: PluginProcessID) -> String {
        revoke(process)
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        let token = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        intake.onQueue { grants[Self.digest(token)] = process }
        return token
    }

    /// 令牌作废(进程退了):挂着的那条 GET 一并断开。内部 queue.sync
    func revoke(_ process: PluginProcessID) {
        let revoked = intake.onQueue { () -> [String] in
            let keys = grants.filter { $0.value == process }.map(\.key)
            for key in keys { grants[key] = nil }
            return keys
        }
        revoked.forEach(intake.release)
    }

    /// 只作废这一把:进程退出的消息可能比同一个进程的新令牌到得晚。内部 queue.sync
    func revoke(token: String) {
        let key = Self.digest(token)
        intake.onQueue { grants[key] = nil }
        intake.release(key)
    }

    // MARK: - 请求(都在 intake 的队列上)

    /// 顺序照 d.1:方法、Host、路径、长度、令牌,正文读完才看内容
    private func route(_ head: WebhookHead) -> LocalHTTPIntake.Route {
        guard head.method == "GET" || head.method == "POST" else {
            return .reply(WebhookResponse(status: 405, message: "只收 GET 与 POST"))
        }
        if let response = WebhookRequest.hostProblem(head, hosts: []) {
            // Webhook 那句教人改写 Host;这个入口本来就不给隧道用
            return .reply(response.status == 421 ? .localOnly : response)
        }
        guard head.target == "/events" else { return .reply(WebhookResponse(status: 404, message: "只有 /events")) }
        let key = Self.bearer(head).map(Self.digest)
        guard head.method == "POST" else { return poll(key) }
        switch WebhookRequest.bodyLength(of: head, limit: PluginEventRequest.maxBodyBytes) {
        case .failure(let response): return .reply(response)
        case .success(let length):
            // 401 也在读完正文之后才回:没读完就关,对方可能只看到连接被重置
            let expects = head.fields["expect"]?.contains { $0.lowercased() == "100-continue" } ?? false
            let owner = key.flatMap { grants[$0] == nil ? nil : $0 }
            return .read(LocalHTTPIntake.Body(length: length, expectsContinue: expects, owner: owner) { [weak self] body in
                self?.post(key, body: body) ?? .reply(.unavailable)
            })
        }
    }

    private func poll(_ key: String?) -> LocalHTTPIntake.Route {
        guard let key, let process = grants[key] else { return .reply(.unknownToken) }
        guard !intake.isHolding(key) else {
            return .reply(WebhookResponse(status: 429, message: "这把令牌已经有一条 GET 挂着",
                                          retryAfter: WebhookResponse.retrySeconds))
        }
        presence(.holding(process))
        let exchange = exchange
        let wait = wait
        let presence = presence
        let empty = WebhookResponse(status: 204, message: "")
        return .hold(LocalHTTPIntake.Hold(
            key: key, limit: wait / .seconds(1) + Self.holdMargin, expired: empty,
            work: {
                guard let job = await exchange.next(for: process, waiting: wait) else { return empty }
                return Self.response(job)
            },
            ended: { presence(.released(process)) }))
    }

    private func post(_ key: String?, body: Data) -> LocalHTTPIntake.Action {
        guard let key, let process = grants[key] else { return .reply(.unknownToken) }
        // 限速在解析之前:不合规的正文解起来一样费事
        let time = now()
        let (limit, retryAfter) = (posts[process.plugin] ?? PluginRateLimit(.posts, now: time)).taking(now: time)
        posts[process.plugin] = limit
        if let retryAfter { return .reply(.tooFast(retryAfter)) }
        switch PluginEventRequest.parse(body) {
        case .failure(let response):
            return .reply(response)
        case .success(.report(let report)):
            let (limit, retryAfter) = (reports[process.plugin] ?? PluginRateLimit(.reports, now: time)).taking(now: time)
            reports[process.plugin] = limit
            if let retryAfter { return .reply(.tooFast(retryAfter)) }
            return take(report, from: process, at: time)
        case .success(.result(let number, let ok, let content)):
            presence(.posted(process))
            let exchange = exchange
            return .handOver {
                guard let outcome = await exchange.report(number, from: process, ok: ok, content: content) else {
                    return WebhookResponse(status: 400, message: "没有这件动作,或者不是交给你的")
                }
                return Self.response(outcome)
            }
        }
    }

    private func take(_ report: PluginEventRequest.Report, from process: PluginProcessID,
                      at time: Date) -> LocalHTTPIntake.Action {
        presence(.posted(process))
        let event = report.event(plugin: process.plugin, instruction: instruction(process.plugin), receivedAt: time)
        let deliver = deliver
        return .handOver({ Self.response(await deliver(event)) }, lane: process.plugin)
    }

    private static func response(_ outcome: IntakeOutcome) -> WebhookResponse {
        switch outcome {
        case .recorded: .accepted
        case .duplicate: .duplicate
        case .refused: .unavailable
        }
    }

    /// 参数原文直接拼进回包:动作号是程序给的,名字只有字母、数字、下划线和连字符,两样都经 JSON 编码
    private static func response(_ job: PluginJob) -> WebhookResponse {
        let encoder = JSONEncoder()
        guard let number = try? encoder.encode(job.number), let name = try? encoder.encode(job.name) else {
            return WebhookResponse(status: 503, message: "动作编不出来")
        }
        let parts = [Data(#"{"action":"#.utf8), number, Data(#","name":"#.utf8), name,
                     Data(#","arguments":"#.utf8), job.arguments, Data("}".utf8)]
        return WebhookResponse(status: 200, message: "", json: parts.reduce(Data(), +))
    }

    private static func bearer(_ head: WebhookHead) -> String? {
        guard case .success(let value?) = head.single("authorization"), value.hasPrefix("Bearer ") else { return nil }
        return String(value.dropFirst("Bearer ".count))
    }

    private static func digest(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

private extension WebhookResponse {
    static let localOnly = WebhookResponse(status: 421, message: "只收本机的请求")
    static let unknownToken = WebhookResponse(status: 401, message: "令牌不认得或已经作废")

    static func tooFast(_ retryAfter: Int) -> WebhookResponse {
        WebhookResponse(status: 429, message: "发得太快", retryAfter: retryAfter)
    }
}
