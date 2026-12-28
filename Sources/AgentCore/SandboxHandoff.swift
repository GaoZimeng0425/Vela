import Foundation

/// 命令里直接写着要交给沙箱外的程序去做的几样(ADR-0025 第 6 节)。门控按它问、沙箱按它去掉对应的那条拦截,
/// 只此一处判断。只认直接写着的:脚本文件里、变量里藏的认不出,那样的沙箱照拦
public enum SandboxHandoff: CaseIterable, Sendable {
    case apps, preferences, docker, tmux, herdr

    public struct Found: Sendable, Equatable {
        /// 沙箱要为这条命令放开的
        public let lifts: Set<SandboxHandoff>
        /// 要不要问用户(只开网页不问)
        public let asks: Bool
    }

    public static func found(in command: String) -> Found {
        let commands = ExecutedCommands.list(command)
        var lifts = RiskyCommand.handoffPrograms(in: command)
        if ScriptCommand.launchesApps(command) { lifts.insert(.apps) }
        let opensLocally = commands.contains(where: opensSomethingLocal) || RiskyCommand.borrowsLaunch(command)
        return Found(lifts: lifts, asks: opensLocally || !lifts.subtracting([.apps]).isEmpty)
    }

    /// 打开本地文件或应用(`open` 只给 http(s) 网址的不算)
    private static func opensSomethingLocal(_ words: [String]) -> Bool {
        let program = words.first.map(CommandSegment.name) ?? ""
        let arguments = words.dropFirst()
        switch program {
        case "open":
            let web = arguments.filter { $0.lowercased().hasPrefix("http://") || $0.lowercased().hasPrefix("https://") }
            return web.isEmpty || !arguments.allSatisfy { web.contains($0) || ["-g", "-n", "-j"].contains($0) }
        case "code", "cursor": return ScriptCommand.opensInFront(words.joined(separator: " "))
        default: return program.hasPrefix("python") && arguments.contains("webbrowser")
        }
    }
}

extension RiskyCommand {
    static func handoffPrograms(in command: String) -> Set<SandboxHandoff> {
        let stripped = CommitMessages.strip(DocumentBodies.strip(command))
        let quoted = CommandSegments.quoted(stripped) ?? CommandSegments.split(stripped)
        var found = Set(withFoundCommands(quoted).compactMap { segment -> SandboxHandoff? in
            switch segment.program {
            case "docker", "podman", "docker-compose": .docker
            case "tmux", "screen": .tmux
            case "hc", "herdr": .herdr
            case "defaults" where segment.arguments.contains { ["write", "delete", "import", "rename"].contains($0) }:
                .preferences
            default: nil
            }
        })
        for inner in embeddedCommands(stripped, quoted) { found.formUnion(handoffPrograms(in: inner)) }
        return found
    }
}
