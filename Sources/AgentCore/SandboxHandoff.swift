import Foundation

/// 命令里直接写着要交给沙箱外的程序去做的几样(ADR-0025 第 6 节)。门控按它问、沙箱按它去掉对应的那条拦截,
/// 只此一处判断。只认直接写着的:脚本文件里、变量里藏的认不出,那样的沙箱照拦
public enum SandboxHandoff: CaseIterable, Sendable {
    /// `apps` = 打开应用与发 Apple 事件;`web` = 只打开网页(只放开 LaunchServices)
    case apps, web, preferences, docker, tmux, herdr

    public struct Found: Sendable, Equatable {
        /// 沙箱要为这条命令放开的
        public let lifts: Set<SandboxHandoff>
        /// 要不要问用户(整条只是打开一个网址的不问)
        public let asks: Bool
    }

    public static func found(in command: String) -> Found {
        // 整条就是一句 open 网址:裸写的网址里不能有 shell 认的字符,别的要整个在单引号里
        if command.wholeMatch(of: /(\/usr\/bin\/)?open( -g)? (https?:\/\/[A-Za-z0-9._~:\/%+=,@-]+|'https?:\/\/[^'\n]+')/) != nil {
            return Found(lifts: [.web], asks: false)
        }
        var lifts = RiskyCommand.handoffPrograms(in: command)
        if ScriptCommand.launchesApps(command) { lifts.insert(.apps) }
        return Found(lifts: lifts, asks: !lifts.isEmpty)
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
