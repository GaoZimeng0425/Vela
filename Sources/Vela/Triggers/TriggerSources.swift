import EventCore
import Foundation
import Network
import Session

/// 两个入口(Webhook、定时)在组装根的接线(ADR-0024 第 6 节第 8 步):
/// - routes.json 与 triggers.json 的变动只经 `TriggerRouteReloader` 进来:监视它们所在的目录,两个文件的指纹真变了才重读
///   (同目录写日志库、定时状态不触发);重读后把路由表此刻的当前表装进 hub,入口配置变了就换给两个入口源。
/// - 换配置与 Webhook 监听的启停都在本类的串行队列上排,不在主线程上 queue.sync;定时源在主线程上,经主队列按先后换。
/// - 例外只有启动时的首次加载(组装根直接调 `reloader.reloadRoutes()`):hub 要拿路由表构造,只能在主线程上同步读一次;
///   那时监视器还没开、重载队列上没有别的活,等的只是读盘(与原先在主线程上直接读路由表一样)。
/// - 两个入口源在 `start()` 之后才开:组装根在看板重放完、两类 Agent 接好之后调——早于启动界线交进日志的入口事件
///   会被干活 Agent 当成上次留下的(报「未处理」)。
/// - Webhook 只在配置里至少有一个 webhook 时监听;端口变了先停再按新端口开,端口被占不自动换,在消息列表提示改 port。
final class TriggerSources: @unchecked Sendable {
    /// 告诉用户的几条路
    struct Notices: Sendable {
        /// 路由表加载的结果(弹不弹按 EventProblemNotice.reportLoad 的口径)
        let routeLoad: @Sendable (RouteTableLoad) -> Void
        /// 要弹的问题(同类 30 秒内只弹一次,见 EventProblemNotice.announce)
        let problem: @Sendable (EventCoreProblem) -> Void
        /// 消息列表里的一行提示
        let message: @MainActor @Sendable (String) -> Void
    }

    let reloader: TriggerRouteReloader
    private let hub: EventHub
    private let notices: Notices
    private let webhook: WebhookSource
    private let schedule: ScheduleSource
    private let wake: ScheduleWakeSignals
    private let port: @Sendable (TriggerConfig) -> UInt16
    /// 写成 `${keychain}` 的密钥去哪取、存(ADR-0040);nil = 没接钥匙串(测试)
    private let secrets: ConfigSecrets?
    private let calendar: Calendar
    private let now: @Sendable () -> Date
    private let queue = DispatchQueue(label: "vela.triggers.apply")
    private var watcher: ConfigFileWatcher?
    /// 每次重载后带这次读入口配置的结果调,在本类的队列上(启动那一次是组装根在主线程上直接发的)。
    /// 设置页靠它跟着文件变;要在启动那一次之前设好,之后不再改
    var onReloaded: (@Sendable (TriggerConfigLoad) -> Void)?
    /// 路由表每次重载后调(主 Agent 能派的活、设置页跟着它);同样只在接线时设一次
    var onRoutes: (@Sendable (RouteTableLoad) -> Void)?
    private let loadLock = NSLock()
    private var lastLoad: TriggerConfigLoad?
    // 以下只在 queue 上读写
    private var started = false
    private var applied: TriggerConfig?
    /// 换给入口源的那份清单,密钥已换成真值:配置没变、钥匙串里换了密钥时靠它看出来
    private var appliedWebhooks: [WebhookTrigger] = []
    /// 要监听的端口(nil = 不监听)
    private var listening: UInt16?
    /// Webhook 启停排成一串:前一次没完后一次不开始
    private var webhookTail: Task<Void, Never>?
    /// 装表与随后的换入口排成一串:新入口配置等它依赖的路由表装进 hub 之后才换给入口源
    /// (同时改了 routes.json 与 triggers.json 时,新 webhook 的第一个请求就按新表收下)
    private var installTail: Task<Void, Never>?

    /// 测试观测点:换完一份入口配置(Webhook 清单与 hosts 已生效)后调,在本类队列上
    private let onApplied: (@Sendable (TriggerConfig) -> Void)?
    /// 测试观测点:Webhook 开始监听后调,带实际端口
    private let onListening: (@Sendable (UInt16) -> Void)?

    /// stateURL:定时的小状态文件;port:按配置取监听端口(测试给 0 让系统挑);onApplied / onListening:测试观测点
    @MainActor
    init(reloader: TriggerRouteReloader, hub: EventHub, notices: Notices, stateURL: URL?,
         secrets: ConfigSecrets? = nil, timer: ScheduleTimer = WallClockTimer(), calendar: Calendar = .autoupdatingCurrent,
         now: @escaping @Sendable () -> Date = { Date() }, port: @escaping @Sendable (TriggerConfig) -> UInt16 = { $0.port },
         onApplied: (@Sendable (TriggerConfig) -> Void)? = nil, onListening: (@Sendable (UInt16) -> Void)? = nil) {
        self.reloader = reloader
        self.hub = hub
        self.notices = notices
        self.port = port
        self.secrets = secrets
        self.calendar = calendar
        self.now = now
        self.onApplied = onApplied
        self.onListening = onListening
        let queue = queue
        webhook = WebhookSource(onBadSignature: { name in
            // 在 Webhook 的队列上同步调:只转投,弹提示的节流交给问题通道(按名字归类,30 秒内一条)
            queue.async {
                notices.problem(.warning("Webhook \(name) 收到签名不对的请求,已拒绝(不产生事件)", area: .intake))
            }
        }, deliver: { event in await hub.submit(event, from: TriggerConfig.webhookEntry) })
        let schedule = ScheduleSource(
            state: ScheduleState(url: stateURL), calendar: calendar, now: { now() }, timer: timer,
            deliver: { event in await hub.submit(event, from: TriggerConfig.scheduleEntry) },
            onMissed: { missed in notices.message(Self.missedText(missed)) })
        self.schedule = schedule
        wake = ScheduleWakeSignals { schedule.refresh() }
    }

    /// 开始监视两个配置文件(组装根在启动加载之后调;入口源要等 start)。
    /// 挂上之后先按指纹看一遍:启动加载到挂上监视之间改的不漏。返回时监视已挂上(测试据此改文件)
    func startWatching() async {
        let watcher = ConfigFileWatcher(files: [reloader.routes.userTableURL, reloader.triggers.url].compactMap { $0 }) {
            [weak self] in self?.queue.async { self?.reloadIfChanged() }
        }
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                self.watcher = watcher
                watcher.start()
                reloadIfChanged()
                continuation.resume()
            }
        }
    }

    /// 两个入口源按当前入口配置开起来(此后配置变了随之换)
    func start() {
        queue.async { [self] in
            started = true
            applyAfterInstall()
        }
    }

    /// 停监视、停两个入口源(测试收尾)。等 Webhook 真停下再返回;应用退出用 `stopForExit`
    func stop() async {
        let tail: Task<Void, Never> = await withCheckedContinuation { continuation in
            queue.async { [self] in
                watcher?.stop()
                watcher = nil
                started = false
                applied = nil
                listening = nil
                let previous = webhookTail
                let webhook = webhook
                let tail = Task.detached {
                    await previous?.value
                    webhook.stop()
                }
                webhookTail = tail
                continuation.resume(returning: tail)
            }
        }
        await tail.value
        await MainActor.run {
            schedule.stop()
            wake.stop()
        }
    }

    /// 在 queue 上调用:监视器有动静
    private func reloadIfChanged() {
        guard let outcome = reloader.reloadIfChanged() else { return }
        take(outcome)
    }

    /// 在 queue 上调用:报这次重载的结果,装表、换入口
    private func take(_ outcome: TriggerRouteReloader.Outcome) {
        report(outcome)
        // 路由表与入口配置成对拍快照:重载只经本队列发起(启动加载在监视器开之前),此刻两边是同一次重载后的组合;
        // 串链里只用快照——连着两次重载时,前一次装表后不会换上后一次的入口配置(它依赖的表还没装)
        chain(table: reloader.routes.current, config: reloader.triggers.current)
    }

    /// 在 queue 上调用:开入口排在在途装表之后,用的是此刻的入口配置快照
    private func applyAfterInstall() {
        chain(table: nil, config: reloader.triggers.current)
    }

    /// 在 queue 上调用:接在 installTail 之后——先装表(给了的话),装完回本队列、已开启才换入口。
    /// 一环连换入口一起做完,下一环才开始,换入口按重载先后落地;等这一环的 Task 做完 = 换入口已经落地
    /// (设置页保存靠的是这一条:返回时新入口已经生效,ADR-0035)。等它的都在队列外,队列上没有人等它
    private func chain(table: RouteTable?, config: TriggerConfig) {
        let previous = installTail
        let hub = hub
        installTail = Task { [self] in
            await previous?.value
            if let table { await hub.install(table) }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                queue.async { [self] in
                    if started { apply(config) }
                    continuation.resume()
                }
            }
        }
    }

    /// 运行中重新加载了干活 Agent(ADR-0031):在本类队列上改 routes.json、换规则、报加载结果,装表与随后的换入口照常串在
    /// 在途装表之后;等新表装进 hub、随后的换入口也做完再返回(调用方随后按它算主 Agent 能派的活)
    func reloadWorkers(_ kinds: [String]) async -> TriggerRouteReloader.Outcome {
        let (outcome, installed): (TriggerRouteReloader.Outcome, Task<Void, Never>?) = await withCheckedContinuation { continuation in
            queue.async { [self] in
                let outcome = reloader.replaceWorkers(kinds)
                report(outcome)
                chain(table: reloader.routes.current, config: reloader.triggers.current)
                continuation.resume(returning: (outcome, installTail))
            }
        }
        await installed?.value
        return outcome
    }

    /// 设置页改路由表(ADR-0064 决定 10):在重载队列上改写并重读,装进 hub 后返回
    func editRoutes(_ change: @escaping @Sendable (RouteTable?, TaskRouteRules) -> RouteTable?)
        async -> Result<Void, ConfigFileSaveError> {
        let (result, installed): (Result<Void, ConfigFileSaveError>, Task<Void, Never>?) = await withCheckedContinuation { continuation in
            queue.async { [self] in
                switch reloader.editRoutes(change) {
                case .failure(let error):
                    continuation.resume(returning: (.failure(error), nil))
                case .success(let outcome):
                    take(outcome)
                    continuation.resume(returning: (.success(()), installTail))
                }
            }
        }
        await installed?.value
        return result
    }

    /// 最近一次读入口配置的结果(启动之后还没有过就是 nil)。设置页打开时对一遍,兜底:结果发出去的时候观察点还没挂上
    /// 的那几次(测试、别的装法会这样),从这里补上
    func latestLoad() -> TriggerConfigLoad? {
        loadLock.withLock { lastLoad }
    }

    /// 设置页保存入口配置(ADR-0035):现读、改、写文件、立刻重读都在重载队列上;读进来了就换给两个入口源
    /// (排在在途的装表之后),等换完再返回。没写成(路由表接不住、写不进)原样带回,文件没动。
    /// `change` 改的是保存这一刻文件里的内容:agent 建改定时走同一条队列,谁也盖不掉谁。
    /// 文件没采用时改的是上一份有效的,写回去会覆盖它(页面上写着)。
    /// `assigning`:这次顺带改哪条定时由谁跑(nil = 不动 routes.json 里已有的)。
    /// `storing`:这几个 Webhook 的明文密钥先存进钥匙串,文件里只写记号;别的不动,那要用户自己点
    func save(storing names: Set<String> = [], assigning assignment: ScheduleAssignment? = nil,
              _ change: @escaping @Sendable (TriggerConfig) -> TriggerConfig)
        async -> Result<TriggerConfigLoad, TriggerConfigSaveError> {
        await saving { [self] in
            let outcome = reloader.reloadForRewrite()
            take(outcome)
            return write(change(outcome.triggers?.config ?? reloader.triggers.current), storing: names, assigning: assignment)
        }
    }

    /// 定时表单「由谁跑」下拉的选项与现状
    func scheduleRunners() async -> ScheduleRunners {
        await withCheckedContinuation { continuation in
            queue.async { [self] in continuation.resume(returning: reloader.scheduleRunners()) }
        }
    }

    /// 整份换掉文件里的内容
    func save(_ config: TriggerConfig, storing names: Set<String> = []) async -> Result<TriggerConfigLoad, TriggerConfigSaveError> {
        await save(storing: names) { _ in config }
    }

    /// 定时请求(ADR-0046):现读文件、改、写回并换给定时源。nil = 做成了(或本来就是这样),否则是原因。
    /// 文件没被采用时不写:手里是上一份,写回去会盖掉用户手改的
    func perform(_ request: ScheduleRequest, redelivered: Bool) async -> String? {
        let history = await scheduleSnapshot().history
        let result = await saving { [self] in
            let outcome = reloader.reloadForRewrite()
            take(outcome)
            guard let load = outcome.triggers, load.origin != .previous else {
                return .failure(.refused(["\(reloader.triggers.fileName) 有错、没有采用,没有写:"] + (outcome.triggers?.problems ?? [])))
            }
            switch ScheduleChange.apply(request, to: load.config, now: now(), calendar: calendar, redelivered: redelivered,
                                        history: history) {
            case .failure(let refusal): return .failure(.refused([refusal.reason]))
            case .success(nil): return .success(outcome)
            case .success(let config?): return write(config, storing: [], assigning: reloader.freshAssignment(for: request))
            }
        }
        switch result {
        case .failure(let error): return error.texts.joined(separator: " ")
        case .success(let load): return load.origin == .previous ? load.problems.joined(separator: " ") : nil
        }
    }

    /// 定时每看完一遍(配置变了、到点、醒来、时钟或时区变了)调一次:对话窗口的定时胶囊跟着它
    @MainActor
    func observeSchedules(_ observer: @escaping @MainActor () -> Void) {
        schedule.onEvaluated = observer
    }

    /// 定时工具看到的当前情况
    @MainActor
    func scheduleSnapshot() -> ScheduleSnapshot {
        let load = latestLoad() ?? TriggerConfigLoad(config: reloader.triggers.current, origin: .none, problems: [])
        return ScheduleSnapshot(load: load, history: schedule.history, runners: RouteEdits.scheduleRunners(in: reloader.routes.current))
    }

    /// 用户点了「存进钥匙串」:现读文件,把明文的都搬进去。不拿最近一次的结果(`latestLoad`)当文件此刻的内容:
    /// routes.json 坏着时它可能还是手改之前那份。文件没采用就不搬——那时手里是上一份,写回去会盖掉用户手改的
    func storeSecrets() async -> Result<TriggerConfigLoad, TriggerConfigSaveError> {
        await saving { [self] in
            let outcome = reloader.reloadForRewrite()
            take(outcome)
            guard let load = outcome.triggers, load.origin == .file else {
                return .failure(.refused(["\(reloader.triggers.fileName) 有错、没有采用,先改好再存:"] + (outcome.triggers?.problems ?? [])))
            }
            return write(load.config, storing: Set(load.config.webhooks.map(\.name)))
        }
    }

    /// 在 queue 上写文件(`write`),再把读回来的换给入口源,等换完返回
    private func saving(_ write: @escaping @Sendable () -> Result<TriggerRouteReloader.Outcome, TriggerConfigSaveError>)
        async -> Result<TriggerConfigLoad, TriggerConfigSaveError> {
        let (result, installed): (Result<TriggerConfigLoad, TriggerConfigSaveError>, Task<Void, Never>?) =
            await withCheckedContinuation { continuation in
                queue.async { [self] in
                    switch write() {
                    case .failure(let error):
                        continuation.resume(returning: (.failure(error), nil))
                    case .success(let outcome):
                        report(outcome)
                        // 保存这条路上重载必读入口配置,outcome.triggers 一定有;没有就当没读回来
                        guard let load = outcome.triggers else {
                            continuation.resume(returning: (.failure(.unwritable("triggers.json 写进去了,但没有读回来")), nil))
                            return
                        }
                        chain(table: reloader.routes.current, config: reloader.triggers.current)
                        continuation.resume(returning: (.success(load), installTail))
                    }
                }
            }
        await installed?.value
        return result
    }

    /// 在 queue 上调用:写文件,该进钥匙串的先进
    private func write(_ config: TriggerConfig, storing names: Set<String>, assigning assignment: ScheduleAssignment? = nil)
        -> Result<TriggerRouteReloader.Outcome, TriggerConfigSaveError> {
        let dropped = reloader.triggers.current.storedSlots.subtracting(config.storedSlots)
        let values = config.plaintextSecrets(of: names)
        let result: Result<TriggerRouteReloader.Outcome, TriggerConfigSaveError>
        if let secrets, !values.isEmpty {
            // 换成记号之后就看不出密钥太短了,先按原样查一遍
            let problems = TriggerConfig.fileProblems(config)
            guard problems.isEmpty else { return .failure(.refused(problems)) }
            result = secrets.storing(values) { reloader.save(config.marking(values.keys), assigning: assignment) }
        } else {
            result = reloader.save(config, assigning: assignment)
        }
        // 配置里已经没有的那几格,钥匙串里也不留;按读回来的算
        if case .success(let outcome) = result, let load = outcome.triggers, load.origin != .previous {
            secrets?.forget(dropped.subtracting(load.config.storedSlots))
        }
        return result
    }

    /// 一个 Webhook 的密钥真值(设置页拷贝、编辑用);钥匙串里没有为 nil
    func secret(of webhook: WebhookTrigger) throws -> String? {
        switch webhook.key {
        case .plain(let secret): secret
        case .keychain: try secrets?.value(webhook.slot)
        }
    }

    /// 应用退出时(主线程上):停定时、停监视、断开 Webhook,最多等 timeout。
    /// 返回值不完全准:true 只说明这次 stop 在时限内做完;被取消的在途启停若已越过取消点,可能在那之后才收尾
    /// (监听随进程退出一并关掉,不影响退出)
    @MainActor
    @discardableResult
    func stopForExit(timeout: TimeInterval = 1) -> Bool {
        schedule.stop()
        wake.stop()
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in
            watcher?.stop()
            watcher = nil
            started = false
            let previous = webhookTail
            let webhook = webhook
            // 不等在途的启停:开到一半的也一并停掉(stop 会取消正在起的监听)
            previous?.cancel()
            webhookTail = Task.detached {
                webhook.stop()
                done.signal()
            }
        }
        return done.wait(timeout: .now() + timeout) == .success
    }

    /// 一次重载的提示:路由表照路由表的口径;入口配置没采用的合成一条弹出,全文记日志
    func report(_ outcome: TriggerRouteReloader.Outcome) {
        if let routes = outcome.routes {
            notices.routeLoad(routes)
            onRoutes?(routes)
            if routes.origin == .user { reportOrphans(in: routes.table) }
        }
        guard let load = outcome.triggers else { return }
        loadLock.withLock { lastLoad = load }
        onReloaded?(load)
        load.problems.forEach { DebugLog.write("入口配置:\($0)") }
        guard load.origin == .previous, let first = load.problems.first else { return }
        let rest = load.problems.count > 1 ? "(另有 \(load.problems.count - 1) 处,见日志)" : ""
        notices.problem(.error("\(reloader.triggers.fileName) 没有采用,沿用上一份有效的配置:\(first)\(rest)", area: .routeTable))
    }

    /// 指给了没读进来的身份的入口:节点照认、表照用,但到点没人做,说出来
    private func reportOrphans(in table: RouteTable) {
        for route in reloader.orphanedEntryRoutes(in: table) {
            notices.problem(.error("\(route.from) 指给了 \(route.to),但 agents/\(route.to).json 没读进来,现在来了也没人处理;改好那个文件,或改由谁跑",
                                   area: .routeTable))
        }
    }

    /// 在 queue 上调用:把入口配置换给两个入口源
    private func apply(_ config: TriggerConfig) {
        let resolved = config.webhooks.map(withSecret)
        let webhooks = resolved.map(\.webhook)
        guard config != applied || webhooks != appliedWebhooks else { return }
        applied = config
        appliedWebhooks = webhooks
        webhook.update(webhooks, hosts: config.hosts)
        for case (let webhook, let problem?) in resolved {
            notices.problem(.error("Webhook「\(webhook.title ?? webhook.name)」收不了请求:\(problem)。在设置的「Webhook 与定时」里编辑它,重新填一次密钥", area: .intake))
        }
        let schedule = schedule
        let isPlaceholder = !reloader.triggers.isAuthoritative
        DispatchQueue.main.async { MainActor.assumeIsolated { _ = schedule.update(config.allSchedules, keepingUnlisted: isPlaceholder) } }
        let wanted: UInt16? = config.webhooks.isEmpty ? nil : port(config)
        if wanted != listening {
            listening = wanted
            restartWebhook(on: wanted, configured: config.port)
        }
        onApplied?(config)
    }

    /// 在 queue 上调用:密钥在钥匙串里的换成真值;取不到能用的就留着记号(请求会被回绝,不会放行),带回原因
    private func withSecret(_ webhook: WebhookTrigger) -> (webhook: WebhookTrigger, problem: String?) {
        guard webhook.key == .keychain else { return (webhook, nil) }
        do {
            guard let secret = try secret(of: webhook) else { return (webhook, "钥匙串里没有它的密钥") }
            guard WebhookKey.isUsable(secret) else { return (webhook, "钥匙串里存的密钥不能用") }
            return (webhook.with(key: .plain(secret)), nil)
        } catch {
            return (webhook, error.localizedDescription)
        }
    }

    /// 在 queue 上调用:按顺序停掉旧的监听、开新的
    private func restartWebhook(on wanted: UInt16?, configured: UInt16) {
        let previous = webhookTail
        let webhook = webhook
        let notices = notices
        let listened = onListening
        let queue = queue
        webhookTail = Task.detached { [self] in
            await previous?.value
            guard let wanted else {
                webhook.stop()
                return
            }
            do {
                let actual = try await webhook.start(port: wanted)
                DebugLog.write("Webhook 开始监听 127.0.0.1:\(actual)")
                listened?(actual)
            } catch is CancellationError {
                return // 被停掉(退出或换端口时取消):不算没开起来,不提示
            } catch {
                // 没开起来:记成没在听,之后配置再变(哪怕端口没改)就再试一次
                await withCheckedContinuation { continuation in
                    queue.async {
                        if self.listening == wanted { self.listening = nil }
                        continuation.resume()
                    }
                }
                let text = Self.listenFailure(error, port: configured)
                DebugLog.write(text)
                await MainActor.run { notices.message(text) }
            }
        }
    }

    static func listenFailure(_ error: Error, port: UInt16) -> String {
        if case NWError.posix(.EADDRINUSE) = error {
            return "Webhook 端口 \(port) 被占用,在设置的「Webhook 与定时」里换一个端口"
        }
        return "Webhook 监听没开起来(端口 \(port)):\(error)"
    }

    static func missedText(_ missed: ScheduleSource.Missed) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "M 月 d 日 HH:mm"
        let title = missed.trigger.title ?? missed.trigger.name
        return "定时「\(title)」\(formatter.string(from: missed.slot)) 那次错过超过 6 小时,没有补"
    }
}
