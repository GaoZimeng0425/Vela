import EventCore

extension SecretMasker {
    /// 一条外来事件里的自由文字:摘要与正文的每个字符串;键名、编号、类型不动
    func mask(_ event: SourceEvent) async -> SourceEvent {
        await settled { await self.maskOnce(event) }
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
