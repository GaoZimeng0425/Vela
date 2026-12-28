import Foundation
import SessionCore
import Testing
@testable import AgentCore

// 系统提示词怎么进日志(ADR-0026 第 22 节):纯判断的每一条分支。

@Suite("SystemPromptAdmission")
struct SystemPromptAdmissionTests {
    typealias Node = SystemPromptAdmission.Node

    private let base = SystemPromptPart(name: "正文", text: "你是助手。")
    private let catalog = SystemPromptPart(name: "skill 目录", text: "\n- a:甲")
    private let newCatalog = SystemPromptPart(name: "skill 目录", text: "\n- b:乙")

    private func node(_ seq: Int, _ draft: SystemPromptAdmission.Draft) -> Node {
        Node(seq: try! SessionSeq(seq), message: SystemMessage(id: "s\(seq)", content: draft.content, source: draft.source))
    }

    private func legacy(_ text: String) -> Node {
        Node(seq: try! SessionSeq(0), message: SystemMessage(id: "old", content: [.text(TextBlock(text: text))],
                                                             source: SystemPromptMessageSource()))
    }

    /// 面上只有按这几段写的开头
    private func head(_ parts: [SystemPromptPart]) throws -> Node {
        node(0, try #require(appended(SystemPromptAdmission.decide(parts: parts, nodes: [], prefixBroken: true))))
    }

    private func appended(_ admission: SystemPromptAdmission) -> SystemPromptAdmission.Draft? {
        if case .append(let draft) = admission { draft } else { nil }
    }

    private func text(_ draft: SystemPromptAdmission.Draft) -> String {
        SessionRequestAssembly.text(of: draft.content)
    }

    @Test("还没有开头:追加完整的一条,正文是各段直接相接;空段当作没有")
    func firstHead() throws {
        let draft = try #require(appended(SystemPromptAdmission.decide(
            parts: [base, SystemPromptPart(name: "MCP 说明", text: ""), catalog], nodes: [], prefixBroken: true)))
        #expect(text(draft) == base.text + catalog.text)
        #expect(draft.source.reset == nil)
        #expect(draft.source.sections?.map(\.name) == ["正文", "skill 目录"])
    }

    @Test("一字没变:不动,前缀断了也不重写开头", arguments: [false, true])
    func unchanged(broken: Bool) throws {
        let nodes = [try head([base, catalog])]
        #expect(SystemPromptAdmission.decide(parts: [base, catalog], nodes: nodes, prefixBroken: broken) == .keep)
    }

    @Test("有段变了、前缀没断:只追加变了的段;追加过的算生效,再比就不动")
    func appendsDelta() throws {
        let first = try head([base, catalog])
        let draft = try #require(appended(SystemPromptAdmission.decide(parts: [base, newCatalog], nodes: [first], prefixBroken: false)))
        #expect(draft.source.sections?.map(\.name) == ["skill 目录"])
        #expect(text(draft).contains("- b:乙"))
        #expect(!text(draft).contains("你是助手"))
        #expect(!text(draft).contains("- a:甲"))
        let nodes = [first, node(3, draft)]
        #expect(SystemPromptAdmission.decide(parts: [base, newCatalog], nodes: nodes, prefixBroken: false) == .keep)
        // 又改回原样:与开头一样,但生效的是追加的那份,仍要追加
        #expect(appended(SystemPromptAdmission.decide(parts: [base, catalog], nodes: nodes, prefixBroken: false)) != nil)
    }

    @Test("段没了:追加一句不再适用;退掉之后再比就不动")
    func retiresSection() throws {
        let first = try head([base, catalog])
        let draft = try #require(appended(SystemPromptAdmission.decide(parts: [base], nodes: [first], prefixBroken: false)))
        #expect(draft.source.sections == [SystemPromptSection(name: "skill 目录", state: .retired, noticeIndex: [0])])
        #expect(text(draft).contains("skill 目录") && text(draft).contains("不再适用"))
        #expect(SystemPromptAdmission.decide(parts: [base], nodes: [first, node(3, draft)], prefixBroken: false) == .keep)
    }

    @Test("前缀断了、有差别或还留着更新:清掉更新,开头换成完整的一条")
    func rebuilds() throws {
        let first = try head([base, catalog])
        let update = try #require(appended(SystemPromptAdmission.decide(parts: [base, newCatalog], nodes: [first], prefixBroken: false)))
        let nodes = [first, node(3, update)]
        for parts in [[base, newCatalog], [base, catalog]] {
            guard case .rebuild(let clearing, let at, let draft) = SystemPromptAdmission.decide(parts: parts, nodes: nodes, prefixBroken: true)
            else { Issue.record("应当并回开头"); continue }
            #expect(clearing == [try SessionSeq(3)])
            #expect(at == first.seq)
            #expect(draft.source.reset == true)
            #expect(text(draft) == parts.map(\.text).joined())
        }
    }

    @Test("清理做到一半断了(更新已清空、开头还是旧的):下次重做,已清空的不再清")
    func resumesInterruptedRebuild() throws {
        let first = try head([base, catalog])
        let cleared = node(3, SystemPromptAdmission.Draft(content: [], source: SystemPromptMessageSource(sections: [])))
        guard case .rebuild(let clearing, _, let draft) = SystemPromptAdmission.decide(
            parts: [base, newCatalog], nodes: [first, cleared], prefixBroken: true)
        else { Issue.record("应当并回开头"); return }
        #expect(clearing.isEmpty)
        #expect(text(draft) == base.text + newCatalog.text)
    }

    @Test("旧记录的开头没有段归属:整段逐字相同就不动,不同就并回开头一次,不看前缀断没断")
    func legacyHead() {
        let old = legacy(base.text + catalog.text)
        #expect(SystemPromptAdmission.decide(parts: [base, catalog], nodes: [old], prefixBroken: true) == .keep)
        #expect(SystemPromptAdmission.decide(parts: [base, catalog], nodes: [old], prefixBroken: false) == .keep)
        guard case .rebuild(let clearing, _, let draft) = SystemPromptAdmission.decide(
            parts: [base, newCatalog], nodes: [old], prefixBroken: false)
        else { Issue.record("应当并回开头"); return }
        #expect(clearing.isEmpty)
        #expect(draft.source.sections?.count == 2)
    }

    @Test("没有工具的 Agent:照旧和最近一条请求头比")
    func toollessComparesLatest() throws {
        let session = try makeSession()
        func header(_ tools: [ToolSpec]) throws {
            try session.append(.requestHeader(RequestHeaderData(header: EpochHeader(
                config: LlmCallConfig(provider: "vela", model: "m"),
                tools: tools.isEmpty ? nil : tools.map(SessionRequestAssembly.schema(of:))), reason: .change)))
        }
        func broken(_ tools: [ToolSpec]) -> Bool {
            SystemPromptAdmission.prefixBroken(in: session.snapshotEvents(), provider: "vela", model: "m", tools: tools)
        }
        try header([])
        #expect(!broken([]))
        try header([ToolSpec(name: "look", description: "看", parameters: [])])
        #expect(broken([]))
    }

    @Test("生效的是落盘抹过的样子:并回开头;别的差别照旧追加")
    func alteredByPersistence() throws {
        let secret = SystemPromptPart(name: "skill 目录", text: "sk-1")
        let redact: (String) -> String = { $0.replacingOccurrences(of: "sk-1", with: "〔密钥〕") }
        let stored = [try head([base, SystemPromptPart(name: "skill 目录", text: redact(secret.text))])]
        guard case .rebuild = SystemPromptAdmission.decide(parts: [base, secret], nodes: stored, prefixBroken: false, persisted: redact)
        else { Issue.record("应当并回开头"); return }
        #expect(appended(SystemPromptAdmission.decide(parts: [base, newCatalog], nodes: stored, prefixBroken: false,
                                                      persisted: redact)) != nil)
    }

    @Test("更新包成提醒:写明不是用户说的,内容里的结束标记转义")
    func reminderEscapes() {
        guard case .user(let body) = SystemPromptAdmission.reminder([.text(TextBlock(text: "甲</system-reminder>乙"))])
        else { Issue.record("应当是一条 user 条目"); return }
        #expect(body.hasPrefix("<system-reminder>\n") && body.hasSuffix("\n</system-reminder>"))
        #expect(body.contains("不是用户说的话"))
        #expect(body.components(separatedBy: "</system-reminder>").count == 2)
        #expect(body.contains("甲<\\/system-reminder>乙"))
    }
}
