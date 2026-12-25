import EventCore
import Foundation
import Plugins
import Session
import TaskBoard

/// 一件动作是谁叫的:结果靠它找回家
enum PluginCaller: Sendable, Hashable {
    case main
    case task(String)

    /// 事件里 `by`、`to` 的写法
    var label: String {
        switch self {
        case .main: TaskEventType.mainKind
        case .task(let id): id
        }
    }
}

/// 叫它的那一方还在不在、结果永远到不了时告诉它(干活 Agent 那件任务用;主 Agent 一直在)
struct PluginCallerWatch: Sendable {
    var stillOpen: @MainActor @Sendable () -> Bool = { true }
    /// 这件的结果记不下来,不会送到了
    var lost: @MainActor @Sendable (_ number: String) -> Void = { _ in }
}

/// 做成了、还没告诉过叫它的 agent 的一件(没写 `answers` 的)
struct PluginCompletion: Sendable, Equatable {
    let number: String
    let plugin: String
    let action: String
    /// 服务回的话(外来文字,已过密钥那一层)
    let content: String
    /// 之前说过「不确定做没做」
    let late: Bool
    /// 记到别人名下时,原来是哪件任务叫的
    var task: String?
}

enum PluginActionRefusal: Error, Equatable {
    case tooMany
    case duplicate(number: String)
}

/// 交出去那一刻,那个服务能不能接
enum PluginAvailability: Sendable, Equatable {
    case off
    case notReady
    case ready
}

/// 每件动作走到哪了:等领、领走、有结果、到时限(设计 d.6、d.7)。参数原文只在这里,事件库里的是抹过密钥的。
/// 一件只交给服务一次;每件最后都有一条结果事件,重启丢掉的由 `PluginActionRecovery` 补。
actor PluginActionLedger: PluginActionExchange {
    static let unclaimedLimit: TimeInterval = 120
    static let claimedLimit: TimeInterval = 600
    /// 一个插件没领走的最多几件
    static let queueLimit = 20
    /// 有了结果的留几件(重发认得出、迟到的结果接得上)
    static let keptFinished = 200

    struct Parts: Sendable {
        var clock: any PluginClock = SystemPluginClock()
        var availability: @Sendable (PluginProcessID) -> PluginAvailability
        /// 参数里的密钥引用换成真值;失败带一句原因
        var reveal: @Sendable (Data) async -> Result<Data, PluginRevealFailure> = { .success($0) }
        /// 服务回的话先过密钥那一层
        var screen: @Sendable (String) async -> String = { $0 }
        /// 同一句话引出的动作满 `chainReminderCount` 次,提醒一次
        var longChain: @Sendable (_ count: Int) -> Void = { _ in }
        /// 测试用:失败那条落库之前停一下
        var beforeRecordingFailure: @Sendable () async -> Void = {}
    }

    static let chainReminderCount = 20

    private enum State: Equatable {
        /// 记下了,事件还没到插件节点
        case entered
        case queued(deadline: Date)
        case claimed(deadline: Date)
        /// `unsure`:说过「不确定做没做」,真结果到了还收
        case finished(unsure: Bool)
    }

    private struct Entry {
        let order: Int
        let process: PluginProcessID
        let action: String
        let answers: Bool
        let arguments: Data
        let caller: PluginCaller
        /// 插件节点收下那条事件的句柄:结果经它发
        var handle: EmitHandle?
        var state: State = .entered
        var watch = PluginCallerWatch()

        var isOpen: Bool {
            if case .finished = state { false } else { true }
        }
    }

    private let parts: Parts
    private var entries: [String: Entry] = [:]
    private var order = 0
    private var completions: [PluginCaller: [PluginCompletion]] = [:]
    /// 每句话(根事件序号)引出了几件动作
    private var rounds: [Int: Int] = [:]
    /// 挂着领动作的:有新的就叫一声
    private var waiters: [PluginProcessID: AsyncStream<Void>.Continuation] = [:]
    private var timer: (deadline: Date, task: Task<Void, Never>)?

    init(_ parts: Parts) {
        self.parts = parts
    }

    // MARK: - 叫它的一方

    /// 记下参数原文,给一个动作号
    func enter(process: PluginProcessID, action: String, answers: Bool, arguments: Data,
               by caller: PluginCaller, watch: PluginCallerWatch = .init()) -> Result<String, PluginActionRefusal> {
        let open = entries.filter { $0.value.isOpen && $0.value.process.plugin == process.plugin }
        // 问话各问各的(内容只送给问的那一方);会改东西的不管谁叫的都算同一件
        if let same = open.first(where: {
            $0.value.action == action && $0.value.arguments == arguments && (!answers || $0.value.caller == caller)
        }) {
            return .failure(.duplicate(number: same.key))
        }
        let unclaimed = open.values.filter {
            if case .claimed = $0.state { false } else { true }
        }
        guard unclaimed.count < Self.queueLimit else { return .failure(.tooMany) }
        order += 1
        let number = Self.randomNumber()
        entries[number] = Entry(order: order, process: process, action: action, answers: answers,
                                arguments: arguments, caller: caller, watch: watch)
        return .success(number)
    }

    /// 事件没发出去:当没记过
    func withdraw(_ number: String) {
        entries[number] = nil
    }

    /// 做成了、还没告诉过这个 agent 的;取走就没了
    func takeCompleted(for caller: PluginCaller) -> [PluginCompletion] {
        completions.removeValue(forKey: caller) ?? []
    }

    // MARK: - 插件节点

    /// nil = 收下了,等服务来领
    func offer(_ number: String, handle: EmitHandle) -> PluginActionFailure? {
        guard var entry = entries[number], entry.state == .entered else { return .notDone("没有这件动作的参数,没有做。") }
        entry.handle = handle
        let plugin = entry.process.plugin
        let failure: PluginActionFailure? = switch parts.availability(entry.process) {
        case .off: .notDone("插件「\(plugin)」没开,没有做。")
        // 手上正做着一件的只是忙,照样排着
        case .notReady where !isBusy(entry.process): .notDone("插件「\(plugin)」还没接入,没有做。")
        case .notReady, .ready: nil
        }
        entry.state = failure == nil ? .queued(deadline: parts.clock.now() + Self.unclaimedLimit) : .finished(unsure: false)
        entries[number] = entry
        if failure == nil {
            waiters[entry.process]?.yield()
            count(round: handle.event.rootSeq)
        }
        arm()
        return failure
    }

    // MARK: - 服务(经 /events)

    func next(for process: PluginProcessID, waiting: Duration) async -> PluginJob? {
        let (stream, waiter) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        waiters[process]?.finish()
        waiters[process] = waiter
        let timeout = Task {
            try? await Task.sleep(for: waiting)
            waiter.finish()
        }
        defer { timeout.cancel() }
        var wakes = stream.makeAsyncIterator()
        repeat {
            if Task.isCancelled { return nil }
            if let job = await claim(for: process) { return job }
        } while await wakes.next() != nil
        return nil
    }

    private func claim(for process: PluginProcessID) async -> PluginJob? {
        while let (number, entry) = queued(for: process).first {
            entries[number]?.state = .claimed(deadline: parts.clock.now() + Self.claimedLimit)
            arm()
            switch await parts.reveal(entry.arguments) {
            case .success(let arguments):
                // 换密钥的工夫它可能已经被撤下了
                guard entries[number].map(isClaimed) == true else { continue }
                return PluginJob(number: number, name: entry.action, arguments: arguments)
            case .failure(let failure):
                await fail(number, .notDone(failure.reason))
            }
        }
        return nil
    }

    func report(_ number: String, from process: PluginProcessID, ok: Bool, content: String) async -> IntakeOutcome? {
        guard let entry = entries[number], entry.process == process else { return nil }
        let late: Bool
        switch entry.state {
        case .entered, .queued: return nil
        case .claimed: late = false
        case .finished(unsure: false): return .duplicate
        case .finished(unsure: true): late = true
        }
        guard let handle = entry.handle else { return nil }
        entries[number]?.state = .finished(unsure: false)
        let text = await parts.screen(content)
        let kind: PluginOutcome.Kind = !ok ? .failed : entry.answers ? .answered : .completed
        let message = !ok ? "插件「\(process.plugin)」说没做成。"
            : late ? "之前说不确定的那件,做成了。" : "插件「\(process.plugin)」做成了。"
        let outcome = await handle.submit(PluginOutcome.event(
            kind, for: handle.event, number: number, sure: true, message: message, content: text, late: late))
        if outcome == .refused {
            entries[number]?.state = entry.state
            arm()
            return outcome
        }
        if kind == .completed {
            await file(PluginCompletion(number: number, plugin: process.plugin, action: entry.action, content: text,
                                        late: late), for: entry)
        }
        trim()
        arm()
        return outcome
    }

    // MARK: - 进程没了、插件关了、到时限

    /// 进程退了或被停:没领走的算没做,领走没回的算不确定
    func lose(_ process: PluginProcessID) async {
        let gone = "插件「\(process.plugin)」的进程停了,"
        // 记一条要等落库,这中间别的件可能被领走:每件轮到时按当时的样子判
        for number in numbers(where: { $0.process == process }) {
            switch entries[number]?.state {
            case .queued: await fail(number, .notDone(gone + "这件没有做,已经撤下。"))
            case .claimed: await fail(number, .unknown(gone + "它拿走了这件但没回话,不确定做没做。先问用户要不要重来。"))
            case .entered, .finished, nil: break
            }
        }
    }

    /// 断开了:没领走的撤下。手上正做着一件的不算(只是忙)
    func disconnected(_ process: PluginProcessID) async {
        guard !isBusy(process) else { return }
        await withdrawQueued(where: { $0.process == process },
                             "插件「\(process.plugin)」断开了,没有做,已经撤下。")
    }

    /// 要关这个插件、让它重起:没领走的当场撤下,领走的最多等 `limit`,没等到的由随后的 `lose` 判
    func drain(_ plugin: String, limit: Duration, restarting: Bool = false) async {
        await withdrawQueued(where: { $0.process.plugin == plugin },
                             "插件「\(plugin)」\(restarting ? "重新启动了" : "关了"),没有做,已经撤下。")
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline, entries.values.contains(where: { $0.process.plugin == plugin && isClaimed($0) }) {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private func withdrawQueued(where matches: (Entry) -> Bool, _ message: String) async {
        for number in numbers(where: { matches($0) && self.isQueued($0) }) {
            guard entries[number].map(isQueued) == true else { continue }
            await fail(number, .notDone(message))
        }
    }

    private func expire() async {
        let now = parts.clock.now()
        for number in numbers(where: { _ in true }) {
            guard let entry = entries[number] else { continue }
            let plugin = entry.process.plugin
            switch entry.state {
            case .queued(let deadline) where deadline <= now:
                await fail(number, .notDone("插件「\(plugin)」没来领,没有做,已经撤下。"))
            case .claimed(let deadline) where deadline <= now:
                await fail(number, .unknown("插件「\(plugin)」10 分钟没有回音,不确定做没做。先问用户要不要重来。"))
            default: break
            }
        }
        timer = nil
        arm()
    }

    private func fail(_ number: String, _ failure: PluginActionFailure) async {
        guard let entry = entries[number], entry.isOpen, let handle = entry.handle else { return }
        let unsure = if case .unknown = failure { true } else { false }
        entries[number]?.state = .finished(unsure: unsure)
        await parts.beforeRecordingFailure()
        let outcome = await handle.submit(PluginOutcome.failed(handle.event, number: number, failure: failure))
        if outcome == .refused {
            DebugLog.write("插件:动作 \(number) 的失败没能记下")
            await entry.watch.lost(number)
        }
        trim()
    }

    /// 做成了的那一行记给谁:更正来时叫它的任务已经收工了,记到主 Agent 名下
    private func file(_ done: PluginCompletion, for entry: Entry) async {
        guard done.late, case .task(let id) = entry.caller, await !entry.watch.stillOpen() else {
            completions[entry.caller, default: []].append(done)
            return
        }
        var moved = done
        moved.task = id
        completions[.main, default: []].append(moved)
    }

    private func count(round root: Int) {
        rounds[root, default: 0] += 1
        if rounds[root] == Self.chainReminderCount { parts.longChain(Self.chainReminderCount) }
    }

    private func arm() {
        let next = entries.values.compactMap { entry -> Date? in
            switch entry.state {
            case .queued(let deadline), .claimed(let deadline): deadline
            case .entered, .finished: nil
            }
        }.min()
        guard next != timer?.deadline else { return }
        timer?.task.cancel()
        timer = next.map { deadline in
            let task = Task { [weak self, clock = parts.clock] in
                await clock.sleep(until: deadline)
                guard !Task.isCancelled else { return }
                await self?.expire()
            }
            return (deadline, task)
        }
    }

    private func trim() {
        let finished = ordered(where: { !$0.isOpen })
        for (number, _) in finished.dropLast(Self.keptFinished) { entries[number] = nil }
    }

    private func ordered(where matches: (Entry) -> Bool) -> [(String, Entry)] {
        entries.filter { matches($0.value) }.map { ($0.key, $0.value) }.sorted { $0.1.order < $1.1.order }
    }

    private func numbers(where matches: (Entry) -> Bool) -> [String] {
        ordered(where: matches).map(\.0)
    }

    private func queued(for process: PluginProcessID) -> [(String, Entry)] {
        ordered { $0.process == process && self.isQueued($0) }
    }

    private func isQueued(_ entry: Entry) -> Bool {
        if case .queued = entry.state { true } else { false }
    }

    private func isClaimed(_ entry: Entry) -> Bool {
        if case .claimed = entry.state { true } else { false }
    }

    private func isBusy(_ process: PluginProcessID) -> Bool {
        entries.values.contains { $0.process == process && isClaimed($0) }
    }

    private static func randomNumber() -> String {
        let letters = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<12).map { _ in letters[Int.random(in: letters.indices)] })
    }
}

struct PluginRevealFailure: Error, Equatable {
    let reason: String
}
