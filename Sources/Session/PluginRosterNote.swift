import AgentCore
import SessionCore

/// 给 agent 的插件清单(ADR-0045 第 5 条):每份都是完整的,步边界上和对话里还看得见的最近一份比,不一样才追加
public struct PluginRosterNote: Sendable, Equatable {
    public let text: String
    /// 说的是「一个都没有」:对话里从没出现过清单时不必说
    public let isEmpty: Bool

    public init(text: String, isEmpty: Bool = false) {
        self.text = text
        self.isEmpty = isEmpty
    }

    /// 插件那一路在步边界上的挂钩名;追加的条目带着它
    static let hook = "插件"

    /// 这条事件是追加进来的清单时给出全文。只认挂钩追加的:用户自己打的、别的挂钩加的不算
    static func text(of event: SessionEvent) -> String? {
        guard case .userMessage(let message) = event.data else { return nil }
        return text(of: message)
    }

    static func text(of message: UserMessage) -> String? {
        // 先只看来源种类:没装插件的人每一步也会扫到这里,别为每条用户的话都造一份来源来比
        guard case .unknown("vela/hook", _) = message.source,
              message.source == SessionRequestAssembly.userSource(hook: hook) else { return nil }
        let text = SessionRequestAssembly.text(of: message.content)
        return text.hasPrefix(ChatProjection.pluginRosterPrefix) ? text : nil
    }

    /// 这一步要追加的;nil = 不用。被压缩盖掉的不在 surface 上,于是再给一份
    func addition(to session: SessionLog) -> String? {
        guard let nodes = try? session.surface().nodes else { return nil }
        let visible = nodes.reversed().lazy.compactMap { session.eventAt(seq: $0).flatMap(Self.text(of:)) }.first
        if let visible { return visible == text ? nil : text }
        if isEmpty, !session.snapshotEvents().contains(where: { Self.text(of: $0) != nil }) { return nil }
        return text
    }
}
