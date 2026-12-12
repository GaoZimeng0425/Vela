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
@MainActor
final class MainAgentPort {
    let runner: MainAgentRunner
    /// 本次打开日志库时的启动界线:不大于它的投递是上次进程留下的
    private let startupBoundary: Int
    /// 按序号查事件类型(判断根事件是不是语音,定播报)
    private let typeOfEvent: @Sendable (Int) async -> String?
    private var handles: [String: EmitHandle] = [:]
    private var handleOrder: [String] = []
    /// 句柄最多留多少条(主 Agent 只用当前这一轮的;留宽一些给排队格)
    private static let handleLimit = 500

    init(runner: MainAgentRunner, startupBoundary: Int, typeOfEvent: @escaping @Sendable (Int) async -> String?) {
        self.runner = runner
        self.startupBoundary = startupBoundary
        self.typeOfEvent = typeOfEvent
    }

    /// 当前这一轮的产出句柄(工具发事件用);还没有输入时为 nil
    var currentHandle: EmitHandle? {
        runner.currentInputID.flatMap { handles[$0] }
    }

    func receive(_ event: SubscriberEvent, emit: EmitHandle) async throws {
        let isInput = event.type.hasPrefix("input.")
        // 上次进程留下的用户的话不自动跑(要用户重说);结果、Webhook、定时是既成的事实,照常转述(ADR-0023 第 10 节第 5 条)
        if isInput, event.seq <= startupBoundary { throw WorkerDeliveryRejected.discardedOnRestart }
        guard let input = try await input(for: event) else { return }
        remember(emit, for: input.id)
        runner.receive(input)
    }

    private func remember(_ handle: EmitHandle, for id: String) {
        handles[id] = handle
        handleOrder.append(id)
        if handleOrder.count > Self.handleLimit { handles[handleOrder.removeFirst()] = nil }
    }

    /// 事件 → 主 Agent 的输入;不该叫醒主 Agent 的(已停止的失败)返回 nil
    private func input(for event: SubscriberEvent) async throws -> MainAgentInput? {
        let id = "event:\(event.seq)"
        let body = Self.fields(event.body)
        switch event.type {
        case "input.utterance":
            let transcript = body["transcript"] ?? event.summary
            return .person(id: id, source: .voice, transcript: transcript, said: body["said"])
        case "input.typed":
            return .person(id: id, source: .text, transcript: body["text"] ?? event.summary)
        case "task.completed", "task.failed", "task.undelivered":
            guard let (title, text) = Self.result(event, body) else { return nil }
            let speaks = event.rootSeq == event.seq ? false : await typeOfEvent(event.rootSeq) == "input.utterance"
            return .event(id: id, source: .task, title: title, body: text, speaks: speaks)
        case let type where type.hasPrefix("webhook."):
            return .event(id: id, source: .webhook, title: event.summary.isEmpty ? type : event.summary,
                          body: Self.rawBody(event.body), speaks: false)
        case let type where type.hasPrefix("schedule."):
            return .event(id: id, source: .schedule, title: event.summary.isEmpty ? type : event.summary,
                          body: Self.rawBody(event.body), speaks: false)
        default:
            throw WorkerDeliveryRejected(description: "主 Agent 不收「\(event.type)」")
        }
    }

    /// 结果三类的标签标题与正文;原因是「已停止」的失败返回 nil(用户刚按下停止,不需要逐条复述)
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
            guard reason != "stopped" else { return nil }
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
        case "approvalDenied": "放行被拒或超时"
        case "processRestart": "进程重启,没做完"
        case "error": "出错"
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

    static func rawBody(_ body: JSON) -> String {
        guard let data = try? JSONEncoder().encode(body) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}
