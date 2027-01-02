import ACPClient
import AgentCore
import Foundation

/// 外部 agent 来问能不能做时怎么答(ADR-0072)。它不问就做了的不经过这里,拦不住
struct ExternalGate {
    enum Verdict: Equatable {
        case allow
        case refuse(String)
        /// 挂卡问用户;`always` = 可以出「始终允许」
        case ask(reason: String, always: Bool)
    }

    /// 用户认得的名字(opencode、Claude Code)
    let agent: String
    let folder: String
    let mode: PermissionMode

    func verdict(on call: ACPToolCall) -> Verdict {
        if mode == .readOnly {
            return ["read", "search"].contains(call.kind) ? .allow : .refuse("现在是只读规划档,只放行读文件与搜文件")
        }
        switch call.kind {
        case "execute": return command(call)
        case "edit":
            let contained = isContained(call)
            return contained && mode == .autoApprove ? .allow : ask("改文件", call, always: contained)
        case "read", "search", "fetch", "think":
            return mode == .autoApprove ? .allow : ask(Self.names[call.kind ?? ""] ?? "动手", call, always: true)
        case "delete", "move": return ask(Self.names[call.kind ?? ""] ?? "动手", call, always: false)
        default: return unknown(call)
        }
    }

    /// 认不出类别的:标题之外把参数也写上卡,太长只写开头
    private func unknown(_ call: ACPToolCall) -> Verdict {
        var parts = [call.title ?? "它没说要动什么"] + call.paths
        if case .object(let fields)? = call.input, !fields.isEmpty, let input = call.input {
            // 参数只占卡上剩下的地方:标题与路径之后
            let room = ScriptCommand.maxCharacters - parts.joined(separator: "\n").count - 1
            parts.append(ScriptCommand.cardExcerpt(input.encoded(), limit: room))
        }
        return card("\(agent) 要用一个工具,允许吗?", parts.joined(separator: "\n"), always: false)
    }

    private static let names = ["read": "读文件", "search": "搜文件", "fetch": "读网页", "think": "派一个子任务", "delete": "删文件", "move": "移动文件"]

    private func command(_ call: ACPToolCall) -> Verdict {
        // 只认写在输入里的命令:标题是给人看的说法,与真跑的可以不一样
        guard let command = call.command else { return ask("跑一条命令(没给出命令原文)", call, always: false) }
        if let reason = ScriptCommand.undisplayableReason(command) ?? RiskyCommand.rejection(of: command) { return .refuse(reason) }
        let risks = RiskyCommand.risks(in: command)
        // 交给别的程序去做的(open -a、docker、tmux……)与 Vela 自己的命令同一条规矩:按高危问
        let handoff = SandboxHandoff.found(in: command)
        let handsOff = handoff.asks && !(risks.contains(.ui) && handoff.lifts == [.apps])
        let isHighRisk = handsOff || risks.contains(where: \.isHighRisk)
        if mode == .autoApprove, !isHighRisk { return .allow }
        let place = ["workdir", "cwd"].lazy.compactMap { call.input?[$0]?.stringValue }.first ?? folder
        return card("\(agent) 要在 \(place) 里跑命令,允许吗?", command, always: !isHighRisk)
    }

    private func ask(_ doing: String, _ call: ACPToolCall, always: Bool) -> Verdict {
        let target = call.paths.isEmpty ? call.input?["url"]?.stringValue ?? call.title ?? "它没说要动什么" : call.paths.joined(separator: "\n")
        return card("\(agent) 要\(doing),允许吗?", target, always: always)
    }

    /// 卡上显示不全、或藏着看不见的字符的,不能让用户点
    private func card(_ question: String, _ body: String, always: Bool) -> Verdict {
        if [question, body].contains(where: { ScriptCommand.undisplayableReason($0) != nil }) { return .refuse("要做的事在放行卡上没法如实显示,已拒绝") }
        return .ask(reason: question + "\n" + body, always: always)
    }

    /// 动到的全在干活目录里、又没有删文件:写了哪些文件才算得出,没写就当不在。
    /// 受保护的(Vela 的配置与放行清单、shell 启动文件、凭据……)与 run_script 同一张表,在目录里也不算
    private func isContained(_ call: ACPToolCall) -> Bool {
        let root = SandboxFolders.canonicalPath(of: folder)
        let protected = SandboxFolders().never().map { $0.lowercased() }
        let inside = { (path: String) in
            let full = path.hasPrefix("/") ? path : root + "/" + path
            guard !full.split(separator: "/").contains("..") else { return false }
            let real = SandboxFolders.canonicalPath(of: full)
            let isProtected = protected.contains { (real.lowercased() + "/").hasPrefix($0 + "/") }
            return real.hasPrefix(root + "/") && !isProtected
        }
        return !call.paths.isEmpty && call.paths.allSatisfy(inside) && call.input?.encoded().contains("*** Delete File") != true
    }
}
