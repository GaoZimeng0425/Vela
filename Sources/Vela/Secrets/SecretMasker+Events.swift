import EventCore
import SecretVault

extension JSON {
    func mappingStrings(_ change: (String) -> String) -> JSON {
        switch self {
        case .string(let text): .string(change(text))
        case .array(let items): .array(items.map { $0.mappingStrings(change) })
        case .object(let fields): .object(fields.mapValues { $0.mappingStrings(change) })
        case .null, .bool, .number: self
        }
    }
}

extension SecretMasker {
    /// 一条外来事件里的自由文字:摘要与正文的每个字符串;键名、编号、类型不动
    func mask(_ event: SourceEvent) async -> SourceEvent {
        // 外面送来的字里写的引用记号不作数:模型照抄进参数会换出真值
        let external = ["webhook.", "plugin."].contains { event.type.hasPrefix($0) }
        let safe = external ? Self.disarmed(event) : event
        return await settled { await self.maskOnce(safe) }
    }

    /// 字面的 `⟦secret:N⟧` 换一种括号:看得出写了什么,换不出东西
    static func disarmed(_ text: String) -> String {
        text.replacingOccurrences(of: SecretRef.openingMark, with: "〔secret:")
    }

    private static func disarmed(_ event: SourceEvent) -> SourceEvent {
        SourceEvent(id: event.id, type: event.type, subject: event.subject, summary: disarmed(event.summary),
                    body: event.body.mappingStrings(disarmed), link: event.link, occurredAt: event.occurredAt)
    }

    private func maskOnce(_ event: SourceEvent) async -> SourceEvent {
        SourceEvent(id: event.id, type: event.type, subject: event.subject, summary: await mask(event.summary, bulk: true),
                    body: await mask(event.body), link: event.link, occurredAt: event.occurredAt)
    }

    private func mask(_ value: JSON) async -> JSON {
        switch value {
        case .string(let text):
            return .string(await mask(text, bulk: true))
        case .array(let values):
            var masked: [JSON] = []
            for value in values { masked.append(await mask(value)) }
            return .array(masked)
        case .object(let fields):
            var masked: [String: JSON] = [:]
            for (key, value) in fields { masked[key] = await mask(value) }
            return .object(masked)
        case .null, .bool, .number:
            return value
        }
    }
}
