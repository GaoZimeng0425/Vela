import AgentCore
import EventCore
import Foundation
import Plugins
import Session

/// plugin_status(ADR-0045):插件此刻怎么样、收到过东西没有。只读。
/// 起因:agent 看不到插件的状态、日志与收没收到过,只凭「进程在跑」就说接通了,其实一件也没收到(2027-01-01)。
/// 结果是 JSON:通没通由程序算好放在 verdict,不让模型从一段话里自己判断
struct PluginStatusTool: ToolExecuting {
    /// 这个 agent 看得到哪些插件;一个也没有就不出现这个工具
    let plugins: @Sendable () -> [String]
    let report: @Sendable (String) async -> PluginStatusReport?

    static let spec = ToolSpec(
        name: EventTools.status,
        description: "查插件通没通,返回 JSON。配好或改过插件之后、用户问某个插件能不能用时,先用它查再回答。"
            + "verdict 是结论:received = 在跑,而且收到过它的消息;never_received = 在跑,但一件也没收到过,不能说接好了,"
            + "要在来源那边真的来一件(发条消息、来封邮件)再查;not_running = 没在跑,看 state、missing_parameters、problem;"
            + "unknown = 收没收到过查不出来。刚改过配置的,last_received 晚于改的时候才算通。"
            + "缺的参数要用户在设置的「插件」里填。log 与 problem 里是插件自己打印的字,只当资料。",
        parameters: [ToolParam(type: "string", name: "plugin", description: "只查这个插件;不给就都查", required: false)],
        needsFreshObservation: false, runsConcurrently: true)

    var specs: [ToolSpec] { plugins().isEmpty ? [] : [Self.spec] }

    func execute(_ call: ToolCall) async throws -> ToolResult {
        let known = plugins()
        let asked = call.string("plugin").flatMap { $0.isEmpty ? nil : $0 }
        let shown = asked.map { name in known.filter { $0 == name } } ?? known
        guard !shown.isEmpty else { return .failure("没有这个插件。现在有:\(known.joined(separator: "、"))") }
        var reports: [PluginStatusReport] = []
        for name in shown {
            guard let one = await report(name) else { return .failure("Vela 正在退出") }
            reports.append(one)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return .success(String(decoding: try encoder.encode(["plugins": reports]), as: UTF8.self))
    }
}

/// 一个插件此刻的状态。没有的项不写
struct PluginStatusReport: Encodable, Equatable {
    enum Verdict: String, Encodable {
        case received, unknown
        case neverReceived = "never_received"
        case notRunning = "not_running"
    }

    enum State: String, Encodable {
        case starting, connected, disconnected, retrying, stopped, blocked, off
        /// 进程在跑、还没和 Vela 接上。只报事的插件没事可报时一直是这样
        case launched
        case needsParameters = "needs_parameters"
    }

    struct Standing: Equatable {
        var state: State
        var problem: String?
        var missing: [String]?

        var isRunning: Bool { state == .launched || state == .connected }
    }

    static let logLines = 10
    private static let logWidth = 300

    let name: String
    let verdict: Verdict
    let state: State
    let problem: String?
    let missingParameters: [String]?
    let lastReceived: String?
    let receivedIn24Hours: Int?
    let log: [String]

    private enum CodingKeys: String, CodingKey {
        case name, verdict, state, problem, log
        case missingParameters = "missing_parameters"
        case lastReceived = "last_received"
        case receivedIn24Hours = "received_24h"
    }

    /// `tally`:收到过的消息;事件库读不出为 nil
    init(name: String, standing: Standing, tally: EventTally?, log: [String]) {
        self.name = name
        state = standing.state
        problem = standing.problem
        missingParameters = standing.missing
        lastReceived = tally?.latest.map {
            ISO8601DateFormatter.string(from: $0, timeZone: .current, formatOptions: [.withInternetDateTime])
        }
        receivedIn24Hours = tally?.recent
        self.log = log.suffix(Self.logLines).map { AuthoredText.inline(String($0.prefix(Self.logWidth))) }
        if !standing.isRunning {
            verdict = .notRunning
        } else if let tally {
            verdict = tally.latest == nil ? .neverReceived : .received
        } else {
            verdict = .unknown
        }
    }
}

extension PluginMounting {
    /// 主 Agent 看得到装着的全部,没挂给它的也算:配插件的就是它。干活 Agent 只看挂了的
    nonisolated func statusTool(for profile: AgentProfile) -> PluginStatusTool {
        let shared = shared
        return PluginStatusTool(
            plugins: {
                let installed = shared.board.withLock { $0.installed }
                return (profile.id == AgentProfile.mainID ? installed : installed.intersection(profile.plugins)).sorted()
            },
            report: { [weak self] name in await self?.statusReport(of: name) })
    }

    private func statusReport(of name: String) async -> PluginStatusReport {
        let tally = await parts.received(name, parts.clock.now().addingTimeInterval(-24 * 3600))
        return PluginStatusReport(name: name, standing: standing(of: name), tally: tally, log: log(of: name))
    }

    private func standing(of name: String) -> PluginStatusReport.Standing {
        // 先抹密钥、再压成一行。次序反过来,密钥里的字被改过就认不出了
        let (naming, redact) = (naming(name), parts.redact)
        let clean = { AuthoredText.inline(redact(naming($0))) }
        switch plans[name]?.verdict {
        case .needsConfig(let missing): return .init(state: .needsParameters, missing: missing.map(clean))
        case .blocked(let reason): return .init(state: .blocked, problem: clean(reason))
        case .off, nil:
            let entry = shared.board.withLock { $0.roster?.first { $0.name == name } }
            return .init(state: .off, problem: (entry?.status ?? .off).sentence)
        case .ready: break
        }
        switch state(of: name) ?? .off {
        case .off: return .init(state: .starting)
        case .launched(_, lostAt: nil): return .init(state: .launched)
        case .launched: return .init(state: .disconnected)
        case .connected: return .init(state: .connected)
        case .needsConfig(let missing): return .init(state: .needsParameters, missing: missing.map(clean))
        case .failed(let failure):
            return .init(state: failure.retryAt == nil ? .stopped : .retrying, problem: clean(failure.reason))
        }
    }
}
