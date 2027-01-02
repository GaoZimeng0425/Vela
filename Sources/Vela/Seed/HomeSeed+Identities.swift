import Darwin
import EventCore
import Foundation
import Session

extension HomeSeed {
    /// 从这一版起身份文件是完整定义,运行时不再看代码里的干活 Agent
    static let identitiesVersion = 3
    /// 改写身份文件前原样留的一份;不放在 agents/ 里,那里只认 .json
    static let identityBackupDirectory = "agents-before-seed"
    static let identityRoutesBackupName = "routes.json.before-identities"

    private struct BadIdentity: Error, CustomStringConvertible {
        let description: String
    }

    static let identitySteps: [Step] = [
        identity(.desktop, writesWhenAbsent: true),
        identity(.retiredRewrite, writesWhenAbsent: false),
        dropRewriteNode,
    ]

    /// 一份身份文件:没有就按出厂写(`writesWhenAbsent`);有就把没写的字段用出厂值补全,写过的原样。
    /// 读不出或写错的文件不动,这一步算没做成,下次启动再试
    private static func identity(_ factory: AgentProfile, writesWhenAbsent: Bool) -> Step {
        Step(name: "identity-\(factory.id)") { home, recorded in
            guard recorded < identitiesVersion else { return }
            let file = home.appendingPathComponent("agents/\(factory.id).json")
            let full = AgentProfileFile.Draft(complete: factory)
            if exists(file) {
                try complete(file, from: full, home: home)
            } else {
                guard writesWhenAbsent else { return }
                try RegularFile.write(AgentProfileFile.fileData(full), to: file)
            }
            let sync = RouteSync(home: home)
            try sync.record(sync.recorded.union([factory.id]))
        }
    }

    private static func complete(_ file: URL, from full: AgentProfileFile.Draft, home: URL) throws {
        let target = file.resolvingSymlinksInPath()
        var mode: mode_t = 0o600
        guard case .success(let data)? = RegularFile.read(target, maxBytes: AgentProfileFile.maxFileBytes, check: { info in
            mode = info.st_mode & 0o777
            return nil
        }) else { throw BadIdentity(description: "\(file.lastPathComponent) 读不出,没有改写") }
        let draft: AgentProfileFile.Draft
        switch AgentProfileFile.parse(data) {
        case .failure(let errors): throw BadIdentity(description: "\(file.lastPathComponent) 写错了,没有改写:\(errors.problems[0])")
        case .success(let parsed): draft = parsed
        }
        let filled = draft.filling(from: full)
        guard filled != draft else { return }
        let backup = home.appendingPathComponent("\(identityBackupDirectory)/\(file.lastPathComponent)")
        try RegularFile.write(data, to: backup, mode: mode)
        try RegularFile.write(AgentProfileFile.fileData(filled), to: target, mode: mode)
    }

    /// 出厂不再带 rewrite:没有 rewrite.json 的安装,把表里它的节点与路由摘掉,免得对不上身份、整张表停用。
    /// 表读不出就算没做成,用户改好后的启动再摘
    private static let dropRewriteNode = Step(name: "rewrite-node") { home, recorded in
        let id = AgentProfile.retiredRewrite.id
        let url = home.appendingPathComponent("routes.json")
        guard recorded < identitiesVersion, !exists(home.appendingPathComponent("agents/\(id).json")), exists(url) else { return }
        let table = try JSONDecoder().decode(RouteTable.self, from: Data(contentsOf: url))
        let next = RouteEdits.removing([id], from: table)
        if next != table { try RouteFile.write(next, to: url, backup: identityRoutesBackupName) }
    }
}
