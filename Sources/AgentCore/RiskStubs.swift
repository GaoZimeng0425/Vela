import Foundation

// 占位:approval-words 的实现合进来时整个文件删掉。只够编译与本分支自己的单测用

public enum CommandRisk: String, CaseIterable, Sendable { case delete, system, remote, exfil, opaque, ui }

public enum RiskyCommand {
    public static func risks(in command: String) -> Set<CommandRisk> {
        var risks: Set<CommandRisk> = []
        if command.hasPrefix("rm ") { risks.insert(.delete) }
        if command.hasPrefix("curl -d") { risks.insert(.exfil) }
        if ScriptCommand.drivesUI(command) { risks.insert(.ui) }
        return risks
    }

    public static func rejection(of command: String) -> String? {
        command.contains("defaults write com.gaozimeng.vela ") ? "不能改 Vela 自己的设置" : nil
    }
}

public enum DangerKind: Sendable, Equatable { case send, delete, pay }

public enum DangerWords {
    public static func kind(of label: String) -> DangerKind? {
        switch label {
        case "发送": .send
        case "删除": .delete
        case "付款": .pay
        default: nil
        }
    }

    public static func display(_ label: String) -> String { String(label.prefix(40)) }
}

public enum ChatApps {
    public static func isChat(_ bundleID: String) -> Bool { bundleID == "com.tencent.xinWeChat" }
    public static func isBrowser(_ bundleID: String) -> Bool { bundleID == "com.apple.Safari" }
}

extension ScriptCommand {
    public static func opensInFront(_ command: String) -> Bool {
        command.hasPrefix("open ") && !command.contains(" -g")
    }
}
