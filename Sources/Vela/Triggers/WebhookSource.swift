import EventCore
import Foundation

/// Webhook 入口(ADR-0024 4.10 第 3 条;事件源,ADR-0015 第 1 条):本地 HTTP 监听 + 验签,过了就发 `webhook.<名>`。
///
/// 安全(2026-12-14 拍板):
/// - 只绑 127.0.0.1(本机进程才连得上;没有绑局域网的开关),端口取入口配置(默认 47800);
/// - 每个 webhook 一把密钥,HMAC-SHA256 签正文,签名不对的请求不产生事件、不写日志库;
/// - Host 只认 127.0.0.1、localhost 与入口配置 hosts 里列的域名(隧道用),别的回 421;
/// 监听、时限与名额在 `LocalHTTPIntake`(与插件入口共用)。
/// - 正文上限 1 MiB、请求头上限 16 KiB、同时至多 8 个连接、一个请求 10 秒内读不完回 408;
///   读完交给 hub 后 30 秒还没结果回 503(对方可重发;hub 之后收下的那条仍按投递号去重)。
/// - 来源由 hub 按入口 id(`webhook`)盖章,请求里写什么都改不了;正文对主 Agent 是资料,不是指令。
/// 回包:收下 202、之前收过(同一投递号)200、事件日志没收下 503(对方可重发),检查不过按 WebhookRequest 的状态码。
final class WebhookSource: @unchecked Sendable {
    static let maxConnections = LocalHTTPIntake.maxConnections
    static let maxPendingHandOvers = LocalHTTPIntake.maxPendingHandOvers

    private let intake: LocalHTTPIntake
    private let deliver: @Sendable (SourceEvent) async -> IntakeOutcome
    private let onBadSignature: @Sendable (String) -> Void
    private let now: @Sendable () -> Date
    // 以下只在 intake 的队列上读写
    private var webhooks: [String: WebhookTrigger] = [:]
    private var hosts: [String] = []

    /// deliver:交给 hub(组装根传 `{ await hub.submit($0, from: TriggerConfig.webhookEntry) }`)。
    /// onBadSignature:某个 webhook 验签没过(只给名字,不带签名与正文)。在本队列上同步调:回调里只转投到别的队列,
    /// 不做重活(组装根转到主线程限流后发问题提示)。
    /// readTimeout:一个请求多少秒内要读完;handOverTimeout:交给 hub 后最多等多久(测试调小)
    init(readTimeout: TimeInterval = 10, handOverTimeout: TimeInterval = 30, now: @escaping @Sendable () -> Date = Date.init,
         onBadSignature: @escaping @Sendable (String) -> Void = { _ in },
         deliver: @escaping @Sendable (SourceEvent) async -> IntakeOutcome) {
        intake = LocalHTTPIntake(label: "vela.webhook", readTimeout: readTimeout, handOverTimeout: handOverTimeout)
        self.now = now
        self.onBadSignature = onBadSignature
        self.deliver = deliver
    }

    /// 换 webhook 清单与额外认的 Host(入口配置变了);进行中的请求按它读完请求头时的那份验。
    /// 内部 queue.sync:不可在主线程上调(组装根在热重载的串行队列上调)
    func update(_ webhooks: [WebhookTrigger], hosts: [String]) {
        let table = Dictionary(webhooks.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        intake.onQueue {
            self.webhooks = table
            self.hosts = hosts
        }
    }

    /// 开始监听 127.0.0.1:port(0 = 由系统挑,测试用);返回实际端口。已在监听的先停掉。
    /// 端口被占等失败抛错,不自动换端口。内部 queue.sync:不可在主线程上调
    func start(port: UInt16) async throws -> UInt16 {
        try await intake.start(port: port) { [weak self] head in
            self?.route(head) ?? .reply(.unavailable)
        }
    }

    /// 停止监听,断开进行中的连接。内部 queue.sync:不可在主线程上调
    func stop() {
        intake.stop()
    }

    private func route(_ head: WebhookHead) -> LocalHTTPIntake.Route {
        switch WebhookRequest.prepare(head, webhooks: webhooks, hosts: hosts) {
        case .failure(let response):
            if response.status == 401, let name = Self.webhookName(in: head, known: webhooks) {
                onBadSignature(name)
            }
            return .reply(response)
        case .success(let request):
            return .read(LocalHTTPIntake.Body(length: request.bodyLength, expectsContinue: request.expectsContinue) { [weak self] body in
                self?.action(request, body: body) ?? .reply(.unavailable)
            })
        }
    }

    /// 验签,过了交给 hub,按结果回包
    private func action(_ request: WebhookRequest.Prepared, body: Data) -> LocalHTTPIntake.Action {
        switch WebhookRequest.event(request, body: body, now: now()) {
        case .failure(let response):
            if response.status == 401 { onBadSignature(request.trigger.name) }
            return .reply(response)
        case .success(let event):
            let deliver = deliver
            return .handOver {
                switch await deliver(event) {
                case .recorded: .accepted
                case .duplicate: .duplicate
                case .refused: .unavailable
                }
            }
        }
    }

    /// 签名头不合格(401)时取出路径里的名字,只认配置里有的
    private static func webhookName(in head: WebhookHead, known: [String: WebhookTrigger]) -> String? {
        let name = String(head.target.dropFirst("/webhook/".count))
        return known[name] == nil ? nil : name
    }
}
