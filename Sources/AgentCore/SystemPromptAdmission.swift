import Foundation
import SessionCore

// 系统提示词怎么进日志(ADR-0026 第 22 节)。模型接口的前缀缓存只认逐字相同的开头,所以面上开头那条
// system 消息能不动就不动:变了的段在历史末尾追加一条,写明以它为准;前缀反正已经断了的时候再并回开头。
// 做法照 DSH 的 system-prompt 包(admission.ts、projection.ts)。

/// 系统提示词的一段。
public struct SystemPromptPart: Sendable, Equatable {
    /// 稳定标识,也是写给模型看的名字
    public let name: String
    public let text: String

    public init(name: String, text: String) {
        self.name = name
        self.text = text
    }
}

/// 把面上的系统提示词对齐到想要的各段,要写什么。
public enum SystemPromptAdmission: Sendable, Equatable {
    /// 不用写
    case keep
    /// 在末尾追加一条:面上还没有 system 节点时是完整的开头,有了就只含变了的段
    case append(Draft)
    /// 并回开头:先把 `clearing` 这几个节点各换成空内容,最后把 `head` 换成完整的一条。
    /// 开头最后写:中途断掉时差别还在,下次重做
    case rebuild(clearing: [SessionSeq], head: SessionSeq, Draft)

    /// 一条待写的 system 消息
    public struct Draft: Sendable, Equatable {
        public let content: [ContentBlock]
        public let source: SystemPromptMessageSource
    }

    /// 面上的一个 system 节点
    public struct Node: Sendable, Equatable {
        public let seq: SessionSeq
        public let message: SystemMessage

        public init(seq: SessionSeq, message: SystemMessage) {
            self.seq = seq
            self.message = message
        }
    }

    /// - Parameters:
    ///   - parts: 这次想要的各段,按拼接次序;空文本的当作没有
    ///   - nodes: 面上现在的 system 节点,按 surface 顺序,第一个是开头
    ///   - prefixBroken: 这次请求的前缀缓存是不是反正已经断了
    ///   - persisted: 落盘会把文本变成什么样(抹密钥);只在有差别时才跑
    public static func decide(parts: [SystemPromptPart], nodes: [Node], prefixBroken: Bool,
                              persisted: (String) -> String = { $0 }) -> SystemPromptAdmission {
        let wanted = parts.filter { !$0.text.isEmpty }
        guard let head = nodes.first else { return .append(full(wanted, reset: false)) }
        let effective = committed(nodes)
        // 旧记录的开头没有段归属:只能整段比;不同就并回开头一次,不看前缀断没断
        let legacy = head.message.source.sections == nil
        let differs = legacy
            ? SessionRequestAssembly.text(of: head.message.content) != wanted.map(\.text).joined()
            : Dictionary(effective.map { ($0.name, $0.text) }) { _, last in last }
            != Dictionary(wanted.map { ($0.name, $0.text) }) { _, last in last }
        // 开头之后还留着的更新
        let stale = nodes.dropFirst().filter { !$0.message.content.isEmpty }.map(\.seq)
        // 生效的是某段落盘抹过的样子:日志是重读回来的,面上那份已不是当时发出去的,追加没有意义,并回开头
        let altered = differs && !legacy && wanted.contains { part in
            effective.contains { $0.name == part.name && $0.text != part.text && $0.text == persisted(part.text) }
        }
        if legacy && differs || altered || prefixBroken && (differs || !stale.isEmpty) {
            return .rebuild(clearing: stale, head: head.seq, full(wanted, reset: true))
        }
        return differs ? .append(delta(from: effective, to: wanted)) : .keep
    }

    /// 生效的段:按顺序折面上的 system 节点。没有段归属的消息不参与
    private static func committed(_ nodes: [Node]) -> [SystemPromptPart] {
        var parts: [SystemPromptPart] = []
        for node in nodes {
            let source = node.message.source
            guard let sections = source.sections else { continue }
            if source.reset == true { parts = [] }
            for section in sections {
                let index = parts.firstIndex { $0.name == section.name }
                guard case .active(_, let contentIndex) = section.state,
                      case .text(let block) = node.message.content[contentIndex] else {
                    if let index { parts.remove(at: index) }
                    continue
                }
                let part = SystemPromptPart(name: section.name, text: block.text)
                if let index { parts[index] = part } else { parts.append(part) }
            }
        }
        return parts
    }

    /// 完整的一条:各段各占一个文本块,依次直接相接就是发出去的系统提示词
    private static func full(_ parts: [SystemPromptPart], reset: Bool) -> Draft {
        let sections = parts.enumerated().map { index, part in
            SystemPromptSection(name: part.name, state: .active(order: index, contentIndex: index))
        }
        return Draft(content: parts.map { .text(TextBlock(text: $0.text)) },
                     source: SystemPromptMessageSource(reset: reset ? true : nil, sections: sections))
    }

    /// 只含变了的段:改了或新增的是一句通知加正文,没了的只有一句通知
    private static func delta(from old: [SystemPromptPart], to wanted: [SystemPromptPart]) -> Draft {
        var content: [ContentBlock] = []
        var sections: [SystemPromptSection] = []
        func add(_ text: String) -> Int {
            content.append(.text(TextBlock(text: text)))
            return content.count - 1
        }
        for (order, part) in wanted.enumerated() where !old.contains(part) {
            let notice = add("系统提示词的「\(part.name)」一段从现在起以下面这份为准,此前的同名内容不再适用:")
            sections.append(SystemPromptSection(name: part.name, state: .active(order: order, contentIndex: add(part.text)),
                                                noticeIndex: [notice]))
        }
        for part in old where !wanted.contains(where: { $0.name == part.name }) {
            let notice = add("系统提示词的「\(part.name)」一段不再适用。")
            sections.append(SystemPromptSection(name: part.name, state: .retired, noticeIndex: [notice]))
        }
        return Draft(content: content, source: SystemPromptMessageSource(sections: sections))
    }
}

extension SystemPromptAdmission {
    /// 开头之后的一条更新在请求里的样子:接口只认一条开头的系统提示词,中途的包成提醒(做法同 DSH 的 llm-pi-ai)
    static func reminder(_ content: [ContentBlock]) -> ConversationItem {
        let blocks = content.compactMap { block in
            if case .text(let text) = block { text.text.trimmingCharacters(in: .whitespacesAndNewlines) } else { nil }
        }
        let body = blocks.joined(separator: "\n\n").replacingOccurrences(of: "</system-reminder>", with: "<\\/system-reminder>")
        return .user("<system-reminder>\n这是应用追加的系统提示词更新,不是用户说的话。以这份为准。\n\n\(body)\n</system-reminder>")
    }

    /// 日志里最近的一条请求头和它的位置;`withTools` 时跳过没有工具的
    static func latestRequestHeader(in events: [SessionEvent], withTools: Bool = false) -> (index: Int, header: EpochHeader)? {
        for index in events.indices.reversed() {
            if case .requestHeader(let data) = events[index].data, !withTools || data.header.tools != nil {
                return (index, data.header)
            }
        }
        return nil
    }

    /// 前缀缓存反正已经断了:还没发过请求;或提供方、模型、工具清单与上一条请求头不同;或之后压缩过。
    /// 只看日志,重启后结论一样。思考强度与输出上限不算。
    /// `tools` 是这个 Agent 平时带的工具:收尾一问那次不带工具,不算清单变了——有工具的跳过没有工具的请求头,
    /// 和最近一条带工具的比,压缩也从那一条往后看。用到才加载的不在开头,多了少了都不算断(第 23 节)
    static func prefixBroken(in events: [SessionEvent], provider: String, model: String, tools: [ToolSpec]) -> Bool {
        guard let last = latestRequestHeader(in: events, withTools: !tools.isEmpty) else { return true }
        if last.header.config.provider != provider || last.header.config.model != model { return true }
        if SessionRequestAssembly.leading(last.header.tools) != SessionRequestAssembly.leading(tools.map(SessionRequestAssembly.schema(of:))) { return true }
        return events[events.index(after: last.index)...].contains { if case .compactionSummary = $0.data { true } else { false } }
    }

    /// 按判出来的结果往日志里写
    static func admit(_ parts: [SystemPromptPart], into session: SessionLog, turn: Int, provider: String, model: String,
                      tools: [ToolSpec], persisted: (String) -> String) throws {
        let nodes = try session.surface().systemNodes.compactMap { node -> Node? in
            guard case .systemMessage(let data)? = session.eventAt(seq: node.seq)?.data else { return nil }
            return Node(seq: node.seq, message: data.message)
        }
        let broken = prefixBroken(in: session.snapshotEvents(), provider: provider, model: model, tools: tools)
        func write(_ draft: Draft, replacing: SessionSeq?) throws {
            let message = SystemMessage(id: UUID().uuidString, content: draft.content, source: draft.source)
            try session.append(.systemMessage(SystemMessageData(turn: turn, step: 0, message: message)),
                               surfaceOp: replacing.map { .replace(startSeq: $0, endSeq: $0) } ?? .append,
                               sourceEventSeqs: replacing.map { [$0] })
        }
        switch decide(parts: parts, nodes: nodes, prefixBroken: broken, persisted: persisted) {
        case .keep:
            break
        case .append(let draft):
            try write(draft, replacing: nil)
        case .rebuild(let clearing, let head, let draft):
            let empty = Draft(content: [], source: SystemPromptMessageSource(sections: []))
            for seq in clearing { try write(empty, replacing: seq) }
            try write(draft, replacing: head)
        }
    }
}
