import Foundation
@testable import AgentCore

/// 只看一条链怎么判(不弹卡、不记账):问的话取合成卡,规则 id 取第一件
enum Verdict: Equatable {
    case pass
    case confirm(ruleID: String, reason: String)
    case reject(reason: String)

    init(_ chain: GateChain, _ call: ToolCall, _ scene: GateScene) {
        switch chain.judge(call, in: scene) {
        case .reject(let reason): self = .reject(reason: reason)
        case .items(let items):
            if let first = items.first {
                self = .confirm(ruleID: first.ask.ruleID, reason: GateChain.card(items.map(\.ask)).reason)
            } else {
                self = .pass
            }
        }
    }
}

/// 除前台以外的标准链
struct RuleProbe {
    let chain = GateChain(rules: GateChain.standard().rules.filter { !($0 is ForegroundRule) })

    func verdict(for call: ToolCall, frontmostBundleID: String?) -> Verdict {
        Verdict(chain, call, GateScene(bundleID: frontmostBundleID))
    }

    /// 这次调用问的几件
    func asks(_ call: ToolCall, in scene: GateScene = GateScene()) -> [GateAsk] {
        guard case .items(let items) = chain.judge(call, in: scene) else { return [] }
        return items.map(\.ask)
    }
}

extension RuleProbe {
    /// 规则 id 写法的那次调用问出来的那一件
    private func ask(for ruleID: String) -> GateAsk? {
        func rest(_ prefix: String) -> String? {
            ruleID.hasPrefix(prefix) ? String(ruleID.dropFirst(prefix.count)) : nil
        }
        if let command = rest("run-script:") { return asks(ToolCall(name: "run_script", args: ["command": command])).first }
        if let name = rest("run-shortcut:") { return asks(ToolCall(name: "run_shortcut", args: ["name": name])).first }
        if let name = rest("quit-app:") { return asks(ToolCall(name: "quit_app", args: ["name": name])).first }
        if ruleID == "cmd-q" { return asks(ToolCall(name: "press_key", args: ["key": "cmd+q"])).first }
        guard ruleID == "terminal-enter" else { return nil }
        return asks(ToolCall(name: "press_key", args: ["key": "enter"]), in: GateScene(bundleID: "com.apple.Terminal")).first
    }

    func alwaysRule(for ruleID: String) -> AlwaysRule? { ask(for: ruleID)?.always }

    func alwaysMatch(ruleID: String, allowed: Set<String>) -> String? {
        ask(for: ruleID).flatMap { AlwaysConfirm().alwaysMatch($0, allowed: allowed) }
    }
}

/// 只有前台那一条规则
struct ForegroundProbe {
    let chain: GateChain
    let appName: @Sendable () -> String?
    let appPID: @Sendable () -> pid_t?

    init(appName: @escaping @Sendable () -> String?, appPID: @escaping @Sendable () -> pid_t? = { nil },
         shown: ShownMark = ShownMark()) {
        chain = GateChain(rules: [ForegroundRule(shown: shown)])
        self.appName = appName
        self.appPID = appPID
    }

    func verdict(for call: ToolCall, frontmostBundleID: String?) -> Verdict {
        Verdict(chain, call, GateScene(bundleID: frontmostBundleID, appName: appName(), appPID: appPID()))
    }

    func ask(_ call: ToolCall) -> GateAsk? {
        guard case .items(let items) = chain.judge(call, in: GateScene(appName: appName(), appPID: appPID())) else { return nil }
        return items.first?.ask
    }
}

/// 固定问一件的规则
struct AlwaysConfirm: GateRule {
    var recheck = false

    func judge(_ call: ToolCall, in scene: GateScene) -> GateJudgement {
        .ask([GateAsk(ruleID: "r", kind: GateClass(key: "r", scope: "测试"), question: "测试拦截", recheck: recheck)])
    }
}

extension GateChain {
    static var alwaysConfirm: GateChain { GateChain(rules: [AlwaysConfirm()]) }
}
