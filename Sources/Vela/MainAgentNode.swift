import CommonTools
import EventCore
import Foundation
import Session
import TaskBoard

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
/// 重启(启动界线以下的投递,ADR-0024 4.4 第 9 条;ADR-0033 第 11.1 节改了后半句):上次进程收下时已经进了收件口的输入
/// 留在会话日志里,重启后由运行器接着处理,重投来的只是回执;任务结果是既成的事实,没进过收件口的照常收下转述;
/// 用户的话、Webhook、定时没进过收件口的不自动跑(上次待取的在消息列表上补一行「未处理」,投递记出错)。
/// hub 接上时从「待取」接着取;原来那套「收下了却没转述的事件重投」不再需要——没读的输入都在日志里,跟着对话接回来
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
    /// 最近收下的一条输入的句柄:只有系统插话的那一轮没有带句柄的输入,派活、捎话用它发(不为插话新造来源)
    private var lastHandle: EmitHandle?
    /// 用户说话了(语音、打字、手机):任务池的「被别的任务叫醒几次」从头数(ADR-0043)
    var onUserInput: (@MainActor () -> Void)?
    /// 附图怎么读、一句话里读图总共等多久(测试换掉)
    var loadImage: @Sendable (URL) -> ImageFileLoader.Load = { ImageFileLoader.jpeg($0) }
    var imageDeadline: Duration = .seconds(30)
    /// 附件目录:只有这下面的链接要认出来(本机盘,查得动)
    var attachmentsRoot = AttachmentStore.standard.root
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

    /// 建口(主 Agent 已接回上一场对话之后调):查启动时主 Agent 名下还待取的投递;上次进程收下、还没读的输入
    /// 留在收件口里等着接着处理,它们的产出句柄随上一个进程没了,按原事件从日志库里重新拿回来
    static func prepare(runner: MainAgentRunner, hub: EventHub, boundary: Int,
                        skills: MainAgentSkills? = nil) async -> MainAgentPort {
        let store = await hub.store
        let pending = Set((try? store?.deliveries(for: TaskRouteRules.mainNodeID, states: [.pending]))?.map(\.seq) ?? [])
        let port = MainAgentPort(runner: runner, startupBoundary: boundary, pendingAtStartup: pending, skills: skills) { seq in
            try? store?.events(in: seq...seq).events.first?.type
        }
        await port.reattachHandles(hub: hub)
        return port
    }

    /// 给收件口里还没读的输入重新拿回产出句柄;那条事件读不出的拿不到(接着处理时主 Agent 发不了事件)
    private func reattachHandles(hub: EventHub) async {
        for id in runner.pendingInputIDs {
            guard let seq = MainAgentRunner.seq(of: id), let handle = await hub.deliveryHandle(node: TaskRouteRules.mainNodeID, eventSeq: seq) else { continue }
            handles[id] = handle
            lastHandle = handle
        }
    }

    /// 还留着的句柄数(测试用)
    var heldHandleCount: Int { handles.count }

    /// 当前这一轮的产出句柄(工具发事件用):这一轮最近读进账的那条输入的;这一轮只有系统插话的,用最近收下的一条的。
    /// 进程起来之后还没收过输入为 nil
    var currentHandle: EmitHandle? {
        guard let id = runner.currentInputID else { return lastHandle }
        return handles[id]
    }

    func receive(_ event: SubscriberEvent, emit: EmitHandle) async throws {
        let stopCount = runner.stopCount
        guard let input = try await input(for: event) else { return }
        // 收下或放弃之后才拿掉备料时的临时行,列表里这句话不断
        defer { runner.endPreparing(input.id) }
        // 上次进程留下的(ADR-0024 4.4 第 9 条):只有任务结果是既成的事实,没进过收件口也照常收下转述。
        // 用户的话、Webhook、定时没进过收件口的不自动跑:上次待取的(还没交到主 Agent 手上进程就退出了)在消息列表上补一行
        // 「未处理」,投递记出错;已经进了收件口的由运行器接着处理,下面只回执
        // 插件动作的结果、定时请求没做成和任务结果一样是既成的事实
        let settled = input.source == .task || event.type.hasPrefix("outcome.") || event.type == ScheduleRequest.failedType
        if event.seq <= startupBoundary, !settled, !runner.hasReceived(input.id) {
            guard pendingAtStartup.contains(event.seq) else { return }
            runner.showUnprocessed(input, recordedAt: event.recordedAt)
            throw WorkerDeliveryRejected.discardedOnRestart
        }
        // 停止之前发出、这时还没进收件口的话(在转图,或排在 hub 里等前一句转图):那一下清不到它,这里自己放弃
        if input.source.isPerson, !runner.hasReceived(input.id),
           runner.stopCount != stopCount || runner.isStopped(recordedAt: event.recordedAt) {
            runner.drop(input, recordedAt: event.recordedAt)
            return
        }
        // 放进收件口(或开新运行)是同步的;等这条落了盘才回 hub(ADR-0033 第 11.4 节)——hub 一记「已取」,日志里已有它,
        // 这之后进程退出,重启接得回它。同一条已在收件口里(上次进程收下、没回执就退出的):只回执,不重复登记句柄
        guard runner.receive(input) else { return }
        // 真的那一行已经在了:不等落盘就拿掉临时行,免得同一句挂两行
        runner.endPreparing(input.id)
        if event.type.hasPrefix("input.") { onUserInput?() }
        handles[input.id] = emit
        lastHandle = emit
        await runner.flush()
    }

    /// 事件 → 主 Agent 的输入;不该叫醒主 Agent 的(已停止的失败)返回 nil。
    /// 根(ADR-0061):自己是根就是自己;否则查根事件的类型——念不念也按它(根是语音的才念)
    private func input(for event: SubscriberEvent) async throws -> MainAgentInput? {
        let id = "event:\(event.seq)"
        let body = Self.fields(event.body)
        let rootType: String? = event.rootSeq == event.seq ? event.type : await typeOfEvent(event.rootSeq)
        let root = rootType.map { InputRoot(type: $0, seq: event.rootSeq) }
        switch event.type {
        case "input.utterance":
            let transcript = body["transcript"] ?? event.summary
            // 选区单独一个字段:按资料夹进账(随机界符围栏),不拼进「用户说」
            return .person(id: id, source: .voice, transcript: transcript, said: body["said"],
                           skillNote: await skillNote(for: transcript), selection: body["selection"] ?? "",
                           omittedSelectionLength: body["selectionOmitted"].flatMap { Int($0) } ?? 0)
        case "input.typed":
            let text = body["text"] ?? event.summary
            // 重投的、上次进程留下的不转图:前者收件口里已经有了,后者只会标「未处理」
            // 停止盖掉的同样不转
            let fresh = event.seq > startupBoundary && !runner.hasReceived(id) && !runner.isStopped(recordedAt: event.recordedAt)
            let listed = Self.attachments(in: event.body)
            // `via` 是事件体里自报的来路:只定来源标签,不参与信任与路由(来源章已由 hub 盖了,ADR-0036 第 3.4 节)
            let source: ChatFeed.Source = body["via"] == InputEntries.phoneVia ? .phone : .text
            if fresh, !listed.isEmpty { runner.beginPreparing(id: id, text: text, source: source, attachments: listed) }
            let attachments = await Self.prepared(listed, converting: fresh, deadline: imageDeadline, linkRoot: attachmentsRoot,
                                                  load: loadImage)
            // `said` 是带指点的正文(ADR-0049);没有就照「用户说」单独成篇,列表里两路都显示原话
            return .person(id: id, source: source, transcript: text, said: body["said"],
                           skillNote: await skillNote(for: text), attachments: attachments)
        case "task.completed", "task.failed", "task.undelivered":
            // 写了收件任务的是干活 Agent 派的活,不归主 Agent(ADR-0044)
            guard ResultAddress(event.body) == nil,
                  let (title, text) = Self.result(type: event.type, subject: event.subject, summary: event.summary, body)
            else { return nil }
            let speaks = rootType == "input.utterance"
            return .event(id: id, source: .task, title: title, body: text, speaks: speaks, root: root)
        case "task.\(TaskEventType.mainKind).notice":
            // 别的 agent 捎来的是资料:标出处,正文随账上的标签一起转义(ADR-0017 第 6 条)
            let speaks = rootType == "input.utterance"
            return .event(id: id, source: .task, title: EventInputLabel.peerTitle(AgentNotice.sender(of: event)),
                          body: EntryEventText.sanitized(body["text"] ?? event.summary), speaks: speaks, root: root)
        case let type where type.hasPrefix("outcome."):
            // 发给干活 Agent 那件任务的不归主 Agent
            guard (body["to"] ?? TaskEventType.mainKind) == TaskEventType.mainKind,
                  let (title, text) = PluginOutcome.text(type: type, body: event.body) else { return nil }
            let speaks = rootType == "input.utterance"
            return .event(id: id, source: .plugin, title: title, body: text, speaks: speaks, root: root)
        case ScheduleRequest.failedType:
            let (title, text) = ScheduleRequest.failureText(summary: event.summary, body: event.body)
            let speaks = rootType == "input.utterance"
            return .event(id: id, source: .schedule, title: title, body: text, speaks: speaks, root: root)
        case let type where EntryEventText.source(of: type) != nil:
            // 任务说明在围栏外,Webhook 正文按资料夹进围栏(EntryEventText)
            return .event(id: id, source: EntryEventText.source(of: type) ?? .webhook, title: EntryEventText.title(event),
                          body: EntryEventText.mainAgentBody(event), speaks: false, root: root)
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
    static func result(type: String, subject: String?, summary: String, _ body: [String: String]) -> (String, String)? {
        // 第二轮起写明是第几轮
        let round = body["round"].map { " 第 \($0) 轮" } ?? ""
        let task = "任务 \(subject ?? "?")" + round
        let notices = body["noticesUnread"].flatMap(Double.init).map { unread in
            "捎话:读到 \(body["noticesRead"] ?? "0") 条,没读 \(Int(unread)) 条"
        }
        switch type {
        case "task.completed":
            let lines = ["结论:\(body["conclusion"] ?? summary)", notices].compactMap { $0 }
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
            if let count = body["stoppedBelow"] {
                return ("\(task) 早已结束,它派出的已停", "停止到的时候它自己已经结束;停掉了它派出的还没做完的 \(count) 件")
            }
            let what = body["of"] == "stop" ? "停止" : "捎话"
            // 别的任务发的那句没送到:写明是谁发的
            let from = body["by"].map { TaskDispatchReceipt.isWellFormedTaskID($0) ? "任务 \($0) 给它的" : "一件任务给它的" } ?? ""
            return ("\(task) \(from)\(what)没送到", body["reason"].map { "\(what)接不上:\($0)" } ?? "\(what)到的时候任务已经结束")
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
    nonisolated static func fields(_ body: JSON) -> [String: String] {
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
