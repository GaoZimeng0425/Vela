import Foundation

/// 跑命令,与往终端里打危险命令。按命令的后果分类(`RiskyCommand`):高危的每次都问,其余按类「始终允许」。
/// 面板没法完整如实展示的(空 / 超长 / 含不可见字符)、给自己放行的,直接拒
public struct ScriptRule: GateRule {
    /// run_script 跑在沙箱里:沙箱管得住的几类不问。终端与编辑器里打字不经过沙箱,不受它影响
    private let sandboxed: Bool
    private let folders: SandboxFolders

    public init(
        sandboxed: Bool = ProcessInfo.processInfo.environment["VELA_SCRIPT_SANDBOX"] != "0",
        folders: SandboxFolders = SandboxFolders()
    ) {
        self.sandboxed = sandboxed
        self.folders = folders
    }

    public func judge(_ call: ToolCall, in scene: GateScene) -> GateJudgement {
        switch call.name {
        case "run_script": script(call)
        case "type_text" where TerminalEnterRule.isShell(scene.bundleID): terminalText(call)
        case "type_text" where TerminalEnterRule.isEditor(scene.bundleID): editorText(call)
        default: .pass
        }
    }

    private func script(_ call: ToolCall) -> GateJudgement {
        guard let command = ScriptCommand.text(of: call) else { return .reject("run_script 缺少命令") }
        if let problem = ScriptCommand.undisplayableReason(command) ?? RiskyCommand.rejection(of: command) {
            return .reject(problem)
        }
        if ReadOnlyRun.isOn { return readOnly(call, command) }
        var risks = Self.ordered(RiskyCommand.risks(in: command))
        var writes: [(path: String, everyTime: Bool)] = []
        if sandboxed {
            for path in folders.requested(in: call) {
                switch folders.judge(path) {
                case .open: continue
                case .ask(let everyTime): writes.append((path, everyTime))
                case .reject(let reason): return .reject(reason)
                }
            }
            // 改 Vela 配置、跑脚本与下载来的代码、看不清的,写不出圈;看不清又在指挥别的应用的除外
            let fenced: Set<CommandRisk> = risks.contains(.ui) ? [.config, .run, .fetch] : [.config, .run, .fetch, .opaque]
            risks.removeAll(where: fenced.contains)
        }
        let found = SandboxHandoff.found(in: command)
        // 只为打开应用、发事件的,已经有「能操作别的应用」那一件就不问第二遍
        let handsOff = sandboxed && found.asks && !(risks.contains(.ui) && found.lifts == [.apps])
        // 放后台的(命令活到这次任务结束)在卡上写明:用户看到的就是将要发生的
        let background = call.bool("background") == true ? "(放后台,这次任务结束才终止)" : ""
        let interface = ScriptCommand.usesForeground(command) ? "(会操作界面,必要时先把目标应用切到前台)" : ""
        let harms = risks.compactMap(Self.harm) + (handsOff ? ["交给别的程序去做,沙箱管不到"] : [])
        let question = "执行命令?\(Self.warning(harms))\(background)\(interface)"
        var kinds = risks.map(Self.kind)
        if handsOff { kinds.append(GateClass(key: "script-handoff", scope: "交给别的程序去做的命令")) }
        // 踩中高危的这一条整条都不给「始终允许」
        let highRisk = handsOff || risks.contains(where: \.isHighRisk)
        // 没有沙箱时:已归类的那几段之外还有别的,连「普通命令」一起问
        if !sandboxed, risks.isEmpty || (!highRisk && RiskyCommand.hasOtherCommands(command)) {
            kinds.insert(GateClass(key: "script", scope: "普通命令"), at: 0)
        }
        var asks = kinds.map {
            GateAsk(ruleID: Self.idPrefix + command, kind: $0, always: highRisk ? nil : $0.always,
                    question: question, detail: command)
        }
        asks += writes.map { write in
            let shown = folders.display(write.path)
            let kind = GateClass(key: SandboxFolders.writeKeyPrefix + write.path, scope: "往 \(shown) 里写")
            return GateAsk(ruleID: Self.idPrefix + command, kind: kind, always: write.everyTime ? nil : kind.always,
                           question: "允许往 \(shown) 里写吗?", detail: command, askEvenWhenAuto: true)
        }
        return asks.isEmpty ? .pass : .ask(asks)
    }

    /// 只读规划档:写文件、联网、指挥别的程序由只读沙箱拦,做不成的事不弹卡、直接回绝;
    /// 只剩读凭据要问——读到的东西能随联网搜索出去
    private func readOnly(_ call: ToolCall, _ command: String) -> GateJudgement {
        guard sandboxed else { return .reject("只读规划档靠沙箱保证只读,现在沙箱关着,命令跑不了") }
        guard folders.requested(in: call).isEmpty else { return .reject("只读规划档什么目录都写不了,去掉 write_folders") }
        let risks = RiskyCommand.risks(in: command)
        // 跑脚本与代码的也回绝:子进程能借 Vela 的辅助功能授权动别的应用、自己调起别的程序,沙箱拦不住
        let harmful = risks.subtracting([.exfil])
        guard harmful.isEmpty, !Self.changesKeychain(command), SandboxHandoff.found(in: command).lifts.isEmpty, !ScriptCommand.usesForeground(command) else {
            return .reject("只读规划档只能跑看东西的命令:改东西、联网、指挥别的程序、跑脚本与代码的都没有执行")
        }
        guard risks.contains(.exfil) else { return .pass }
        return .ask([GateAsk(ruleID: Self.idPrefix + command, kind: Self.kind(.exfil), always: nil,
                             question: "执行命令?\(Self.warning([Self.harm(.exfil)].compactMap(\.self)))", detail: command)])
    }

    /// `security` 增删改钥匙串走系统服务,沙箱的禁写拦不住
    private static func changesKeychain(_ command: String) -> Bool {
        RiskyCommand.segments(of: command).contains { segment in
            guard segment.program == "security", let verb = segment.arguments.first(where: { !$0.hasPrefix("-") }) else { return false }
            return ["add-", "delete-", "set-"].contains(where: verb.hasPrefix)
        }
    }

    /// 规则 id 的前缀,后面是命令原文
    static let idPrefix = "run-script:"

    private func typedText(_ call: ToolCall) -> String {
        (call.string("text") ?? "").replacingOccurrences(of: "\r", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 终端里打字:字里带要问的命令的,打字那一步就问;普通命令不问
    private func terminalText(_ call: ToolCall) -> GateJudgement {
        let text = typedText(call)
        if let problem = RiskyCommand.rejection(of: text, typedIntoTerminal: true) { return .reject(problem) }
        let risks = Self.ordered(RiskyCommand.risks(in: text))
        return ask(typing: text, risks: risks)
    }

    /// 编辑器(可能是它的集成终端):分不清打的是代码还是命令,只在某一段的程序名踩中高危时问
    private func editorText(_ call: ToolCall) -> GateJudgement {
        let text = typedText(call)
        if let problem = RiskyCommand.selfHarm(RiskyCommand.segments(of: text)) { return .reject(problem) }
        let risks = Self.ordered(RiskyCommand.programRisks(in: text).filter(\.isHighRisk))
        return ask(typing: text, risks: risks)
    }

    private func ask(typing text: String, risks: [CommandRisk]) -> GateJudgement {
        guard !risks.isEmpty else { return .pass }
        // 打字是一次打完的,太长不拒:卡上只显示开头
        if ScriptCommand.hasHiddenCharacters(text) { return .reject("要打的字里有不可见或双向控制字符,面板显示会与实际不一致,已拒绝") }
        let question = "往终端里打这条命令?\(Self.warning(risks.compactMap(Self.harm)))"
        let highRisk = risks.contains(where: \.isHighRisk)
        return .ask(risks.map(Self.kind).map {
            GateAsk(ruleID: "terminal-text", kind: $0, always: highRisk ? nil : $0.always, question: question,
                    detail: ScriptCommand.cardExcerpt(text))
        })
    }

    private static func ordered(_ risks: Set<CommandRisk>) -> [CommandRisk] {
        CommandRisk.allCases.filter(risks.contains)
    }

    private static func warning(_ harms: [String]) -> String {
        return harms.isEmpty ? "" : "它会\(harms.joined(separator: "、"))"
    }

    /// 问话里接在「它会」后面的;能操作界面的由括号里那句说
    private static func harm(_ risk: CommandRisk) -> String? {
        switch risk {
        case .delete: "删除文件或丢弃改动"
        case .system: "提权或改系统"
        case .config: "改 Vela 自己的配置(里面写的程序会由 Vela 跑起来)"
        case .remote: "改写远端"
        case .exfil: "往外传东西或碰凭据"
        case .opaque: "运行看不清内容的代码"
        case .send: "发消息"
        case .pay: "付款"
        case .fetch: "装软件包、跑容器或下载来的代码、改工具设置"
        case .push: "推送到远端"
        case .run: "运行脚本文件或代码"
        case .kill: "结束进程"
        case .ui: nil
        }
    }

    private static func kind(_ risk: CommandRisk) -> GateClass {
        let scope = switch risk {
        case .delete: "删除文件或丢弃改动的命令"
        case .system: "提权或改系统的命令"
        case .config: "改 Vela 配置的命令"
        case .remote: "改写远端的命令"
        case .exfil: "往外传或碰凭据的命令"
        case .opaque: "看不清做什么的命令"
        case .send: "发消息的脚本"
        case .pay: "付款的脚本"
        case .fetch: "装软件包、跑容器和下载来的代码、改工具设置"
        case .push: "git push(不含强推、删分支)"
        case .ui: "能操作别的应用的脚本"
        case .run: "运行脚本文件或代码"
        case .kill: "结束进程"
        }
        return GateClass(key: "script-\(risk.rawValue)", scope: scope)
    }
}
