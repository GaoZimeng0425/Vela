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
        // 打字、语音、定时是用户自己写的;别的来源认出的密钥算成批,名单满了先忘它们
        let bulk = !["input.", "schedule."].contains { event.type.hasPrefix($0) }
        // 整条事件合用一份额度,重来的那一遍也不另给
        let allowance = Self.eventAllowance()
        return await settled { await self.maskOnce(safe, bulk: bulk, allowance: allowance) }
    }

    /// 字面的 `⟦secret:N⟧` 换一种括号:看得出写了什么,换不出东西
    static func disarmed(_ text: String) -> String {
        text.replacingOccurrences(of: SecretRef.openingMark, with: "〔secret:")
    }

    private static func disarmed(_ event: SourceEvent) -> SourceEvent {
        SourceEvent(id: event.id, type: event.type, subject: event.subject, summary: disarmed(event.summary),
                    body: event.body.mappingStrings(disarmed), link: event.link, occurredAt: event.occurredAt)
    }

    private func maskOnce(_ event: SourceEvent, bulk: Bool, allowance: Allowance) async -> SourceEvent {
        SourceEvent(id: event.id, type: event.type, subject: event.subject,
                    summary: await mask(event.summary, bulk: bulk, allowance: allowance, caching: false),
                    body: await mask(event.body, bulk: bulk, allowance: allowance), link: event.link,
                    occurredAt: event.occurredAt)
    }

    private func mask(_ value: JSON, bulk: Bool, allowance: Allowance) async -> JSON {
        switch value {
        case .string(let text):
            return .string(await mask(text, bulk: bulk, allowance: allowance, caching: false))
        case .array(let values):
            var masked: [JSON] = []
            for value in values { masked.append(await mask(value, bulk: bulk, allowance: allowance)) }
            return .array(masked)
        case .object(let fields):
            var masked: [String: JSON] = [:]
            for (key, value) in fields { masked[key] = await mask(value, bulk: bulk, allowance: allowance) }
            return .object(masked)
        case .null, .bool, .number:
            return value
        }
    }
}
