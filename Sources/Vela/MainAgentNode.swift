import Foundation
import EventCore
import Session

/// 主 Agent 的节点适配器(ADR-0024 4.3 第 4 条):事件一到就收下、立即返回,自己分流——
/// 用户的话(`input.*`)进插队格,任务结果、Webhook、定时进排队格;原因是「已停止」的失败不进(4.4 第 6 条)。
/// 主 Agent 空闲时直接开一轮。适配器要是占着事件等这一轮跑完,插话就读不到了。
struct MainAgentNode: EventNode {
    let id = TaskRouteRules.mainNodeID
    let port: MainAgentPort

    func handle(_ event: SubscriberEvent, emit: EmitHandle) async throws {
        try await port.receive(event, emit: emit)
    }
}

/// 主 Agent 与 EventHub 之间的口:把事件转成主 Agent 的输入,记下每条输入的产出句柄——
/// 主 Agent 的工具发事件时用当前这一轮最近读进账的那条输入的句柄,深度与根序号由 hub 按它推算。
/// 句柄在那条输入的那一轮结束(或被手动停止作废)时放掉。
///
/// 重启(启动界线以下的投递,ADR-0024 4.4 第 9 条):用户的话、Webhook、定时不自动跑(待取的上屏标「未处理」、
/// 记「出错:进程重启时丢弃」,已取的跳过);任务结果三类只接两种——上次还待取的,和上次收下了却没转述的
/// (主 Agent 从会话记录读回的 `unreadEventIDs`)。组装根让 hub 从这些里最早的一条起重放一遍,其余已处理过的跳过。
@MainActor
final class MainAgentPort {
    let runner: MainAgentRunner
    /// 本次打开日志库时的启动界线:不大于它的投递是上次进程留下的
    private let startupBoundary: Int
    /// 启动时主 Agent 名下还「待取」的投递序号
    private let pendingAtStartup: Set<Int>
    /// 按序号查事件类型(判断根事件是不是语音,定播报)
    private let typeOfEvent: @Sendable (Int) async -> String?
    private var handles: [String: EmitHandle] = [:]
    /// skill 库:用户的话里 `$名字` 点名的,正文附进这条输入的账(ADR-0030);nil = 不认点名
    private let skills: MainAgentSkills?

    init(runner: MainAgentRunner, startupBoundary: Int, pendingAtStartup: Set<Int> = [], skills: MainAgentSkills? = nil,
         typeOfEvent: @escaping @Sendable (Int) async -> String?) {
        self.runner = runner
        self.skills = skills
        self.startupBoundary = startupBoundary
        self.pendingAtStartup = pendingAtStartup
        self.typeOfEvent = typeOfEvent
        runner.onInputsSettled = { [weak self] ids in
            for id in ids { self?.handles[id] = nil }
        }
    }

    /// 建口并定接上的方式(主 Agent 已装好账之后调):查启动时主 Agent 名下还待取的投递,
    /// 有上次待取或收下了却没转述的事件就从最早那条起重放,否则接着取
    static func prepare(runner: MainAgentRunner, hub: EventHub, boundary: Int,
                        skills: MainAgentSkills? = nil) async -> (port: MainAgentPort, start: DeliveryStart) {
        let store = await hub.store
        let pending = Set((try? store?.deliveries(for: TaskRouteRules.mainNodeID, states: [.pending]))?.map(\.seq) ?? [])
        let port = MainAgentPort(runner: runner, startupBoundary: boundary, pendingAtStartup: pending, skills: skills) { seq in
            try? store?.events(in: seq...seq).events.first?.type
        }
        let from = replayStart(unreadEventIDs: runner.unreadEventIDs, pending: pending, boundary: boundary)
        return (port, from.map { .replay(from: $0) } ?? .resume)
    }

    /// 重启后要从哪条起重放(上次待取的、没转述的事件里最早的一条);没有就不重放
    static func replayStart(unreadEventIDs: Set<String>, pending: Set<Int>, boundary: Int) -> Int? {
        let unread = unreadEventIDs.compactMap(MainAgentRunner.seq(of:))
        return (unread + pending.filter { $0 <= boundary }).min()
    }

    /// 还留着的句柄数(测试用)
    var heldHandleCount: Int { handles.count }

    /// 当前这一轮的产出句柄(工具发事件用);还没有输入时为 nil
    var currentHandle: EmitHandle? {
        runner.currentInputID.flatMap { handles[$0] }
    }

    func receive(_ event: SubscriberEvent, emit: EmitHandle) async throws {
        guard let input = try await input(for: event) else { return }
        if event.seq <= startupBoundary {
            let wasPending = pendingAtStartup.contains(event.seq)
            // 上次进程留下的(ADR-0024 4.4 第 9 条):只有任务结果三类是既成的事实,照常转述——上次待取的,
            // 和上次收下了却没转述的(主 Agent 从会话记录认领);重放里已处理过的跳过。
            // 用户的话、Webhook、定时不自动跑:上次待取的(从没进过收件口)在消息列表上补一行「未处理」,投递记出错;
            // 进过收件口却没读的,主 Agent 回填时已标「未处理」
            guard input.source == .task else {
                guard wasPending else { return }
                runner.showDiscarded(input)
                throw WorkerDeliveryRejected.discardedOnRestart
            }
            guard wasPending || runner.claimUnreadEvent(input.id) else { return }
        }
        // 放进格(或开新运行)是同步的;等这条的旁注写盘之后才回 hub——hub 一记「已取」,文件里已有旁注,
        // 这之后进程退出,重启时它算没读
        guard let noted = runner.receive(input) else { return }  // 同一条已收过:不登记句柄
        handles[input.id] = emit
        await noted.value
    }

    /// 事件 → 主 Agent 的输入;不该叫醒主 Agent 的(已停止的失败)返回 nil
    private func input(for event: SubscriberEvent) async throws -> MainAgentInput? {
        let id = "event:\(event.seq)"
        let body = Self.fields(event.body)
        switch event.type {
        case "input.utterance":
            let transcript = body["transcript"] ?? event.summary
            // 选区单独一个字段:按资料夹进账(随机界符围栏),不拼进「用户说」
            return .person(id: id, source: .voice, transcript: transcript, said: body["said"],
                           skillNote: await skillNote(for: transcript), selection: body["selection"] ?? "",
                           omittedSelectionLength: body["selectionOmitted"].flatMap { Int($0) } ?? 0)
        case "input.typed":
            let text = body["text"] ?? event.summary
            return .person(id: id, source: .text, transcript: text, skillNote: await skillNote(for: text))
        case "task.completed", "task.failed", "task.undelivered":
            guard let (title, text) = Self.result(event, body) else { return nil }
            let speaks = event.rootSeq == event.seq ? false : await typeOfEvent(event.rootSeq) == "input.utterance"
            return .event(id: id, source: .task, title: title, body: text, speaks: speaks)
        case let type where EntryEventText.source(of: type) != nil:
            // 任务说明在围栏外,Webhook 正文按资料夹进围栏(EntryEventText)
            return .event(id: id, source: EntryEventText.source(of: type) ?? .webhook, title: EntryEventText.title(event),
                          body: EntryEventText.mainAgentBody(event), speaks: false)
        default:
            throw WorkerDeliveryRejected(description: "主 Agent 不收「\(event.type)」")
        }
    }

    /// 用户的话里点名的 skill 那一段(只认人的话:任务结果、Webhook、定时不走这里);读盘放到后台
    private func skillNote(for text: String) async -> String {
        guard let skills, !SkillMentions.names(in: text).isEmpty else { return "" }
        return await Task.detached { await skills.note(for: text) }.value
    }

    /// 结果三类的标签标题与正文。原因是「已停止」的:主 Agent 自己用停止任务停的返回 nil(它已经知道);
    /// 用户在任务卡 / 任务面板上点停止的(带 `stoppedBy: user`)照常转述——那是主 Agent 不知道的事(4.4 第 6 条)
    static func result(_ event: SubscriberEvent, _ body: [String: String]) -> (String, String)? {
        let task = "任务 \(event.subject ?? "?")"
        let notices = body["noticesUnread"].flatMap(Double.init).map { unread in
            "捎话:读到 \(body["noticesRead"] ?? "0") 条,没读 \(Int(unread)) 条"
        }
        switch event.type {
        case "task.completed":
            let lines = ["结论:\(body["conclusion"] ?? event.summary)", notices].compactMap { $0 }
            return ("\(task) 完成", lines.joined(separator: "\n"))
        case "task.failed":
            let reason = body["reason"] ?? "error"
            if reason == "stopped" {
                guard body["stoppedBy"] == WorkerAgentPool.stoppedByUserValue else { return nil }
                let lines = ["用户在任务卡或任务面板上点了停止", body["detail"].map { "说明:\($0)" }, notices].compactMap { $0 }
                return ("\(task) 已停止", lines.joined(separator: "\n"))
            }
            let lines = ["原因:\(reasonText(reason))", body["detail"].map { "说明:\($0)" }, notices].compactMap { $0 }
            return ("\(task) 失败", lines.joined(separator: "\n"))
        default:
            let what = body["of"] == "stop" ? "停止" : "捎话"
            return ("\(task) \(what)没送到", "\(what)到的时候任务已经结束")
        }
    }

    static func reasonText(_ raw: String) -> String {
        switch raw {
        case "stepsExhausted": "步数用尽"
        case "stuck": "原地打转"
        case "approvalDenied": "放行被拒或超时"
        case "processRestart": "进程重启,没做完"
        case "error": "出错"
        case "truncated": "输出被截断"
        default: raw
        }
    }

    /// 正文对象里的标量字段(数字写成整数文字)
    static func fields(_ body: JSON) -> [String: String] {
        guard case .object(let object) = body else { return [:] }
        return object.compactMapValues { value in
            switch value {
            case .string(let text): text
            case .number(let number): number.rounded() == number ? String(Int(number)) : String(number)
            case .bool(let flag): String(flag)
            default: nil
            }
        }
    }
}
