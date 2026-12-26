import Foundation

/// 看不清会做什么、归高危的几种写法
extension RiskyCommand {
    private static let harmlessValues: Set<String> = ["", "cat", "less", "true", ":"]
    private static let gitProgramVariables = ["GIT_SSH_COMMAND", "GIT_EDITOR", "GIT_PAGER", "GIT_EXTERNAL_DIFF"]

    static func hidesWhatRuns(_ command: String, _ segments: [CommandSegment]) -> Bool {
        if segments.contains(where: isUnseenAction) { return true }
        if segments.contains(where: { $0.program == "osascript" }), ScriptCommand.hasUnseenOsascript(command) {
            return true
        }
        let clicksByPosition = command.range(of: "CGEvent|pyautogui", options: [.regularExpression, .caseInsensitive]) != nil
        return clicksByPosition && segments.contains(where: runsCode)
    }

    private static func isUnseenAction(_ segment: CommandSegment) -> Bool {
        let program = segment.program
        let arguments = segment.arguments
        if program == "cliclick" || program == "automator" { return true }
        if program == "shortcuts", arguments.first == "run" { return true }
        if ["scpt", "scptd", "applescript"].contains((program as NSString).pathExtension) { return true }
        return program == "git" && (definesShellAlias(arguments) || setsProgramVariable(segment.words))
    }

    /// `git -c alias.x=!命令`
    private static func definesShellAlias(_ arguments: [String]) -> Bool {
        zip(arguments, arguments.dropFirst()).contains { option, value in
            option == "-c" && value.range(of: #"^alias\.[^=]+=!"#, options: .regularExpression) != nil
        }
    }

    /// `GIT_SSH_COMMAND=… git …`:git 会去跑赋的那条。`GIT_PAGER=cat` 这类常见的无害值放过
    private static func setsProgramVariable(_ words: [String]) -> Bool {
        words.contains { word in
            gitProgramVariables.contains { name in
                word.hasPrefix(name + "=") && !harmlessValues.contains(String(word.dropFirst(name.count + 1)))
            }
        }
    }

    /// 会把命令里写的代码跑起来的
    private static func runsCode(_ segment: CommandSegment) -> Bool {
        let program = segment.program
        if CommandSegment.isInterpreter(program) || program == "osascript" { return true }
        return program == "swift" && segment.arguments.contains { $0 == "-e" || $0 == "-" || $0.hasSuffix(".swift") }
    }
}
