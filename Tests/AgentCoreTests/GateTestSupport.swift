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
                self = .confirm(ruleID: first.ruleID, reason: GateChain.card(items).reason)
            } else {
                self = .pass
            }
        }
    }
}

extension GateChain {
    /// 标准链,脚本按没有沙箱判(查归类、记账、权限档的测试用)
    static func unsandboxed() -> GateChain {
        GateChain(rules: standard().rules.map { $0 is ScriptRule ? ScriptRule(sandboxed: false) : $0 })
    }
}

/// 除前台以外的标准链
struct RuleProbe {
    // 这些测试查的是归类与记账:脚本按没有沙箱判;有沙箱时问什么见 SandboxGateTests
    let chain = GateChain(rules: GateChain.unsandboxed().rules.filter { !($0 is ForegroundRule) })

    func verdict(for call: ToolCall, frontmostBundleID: String?) -> Verdict {
        Verdict(chain, call, GateScene(bundleID: frontmostBundleID))
    }

    /// 这次调用问的几件
    func asks(_ call: ToolCall, in scene: GateScene = GateScene()) -> [GateAsk] {
        guard case .items(let items) = chain.judge(call, in: scene) else { return [] }
        return items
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
        return items.first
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
