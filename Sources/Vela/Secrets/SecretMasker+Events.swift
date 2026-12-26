import EventCore
import SecretVault

extension JSON {
    /// `keys`:对象的键名也一起换(换完撞名的只留一个)
    func mappingStrings(keys: Bool = false, _ change: (String) -> String) -> JSON {
        switch self {
        case .string(let text): .string(change(text))
        case .array(let items): .array(items.map { $0.mappingStrings(keys: keys, change) })
        case .object(let fields):
            .object(Dictionary(fields.sorted { $0.key < $1.key }.map {
                (keys ? change($0.key) : $0.key, $0.value.mappingStrings(keys: keys, change))
            }, uniquingKeysWith: { first, _ in first }))
        case .null, .bool, .number: self
        }
    }
}

extension SecretMasker {
    /// 一条事件里的自由文字:摘要与正文的每个字符串。外面送来的连键名一起清洗、认密钥;编号、类型不动
    func mask(_ event: SourceEvent) async -> SourceEvent {
        // 外面送来的字里写的引用记号不作数:模型照抄进参数会换出真值
        let external = ["webhook.", "plugin."].contains { event.type.hasPrefix($0) }
        let safe = external ? Self.cleaned(event) : event
        // 打字、语音、定时是用户自己写的;别的来源认出的密钥算成批,名单满了先忘它们
        // 用户自己的那几类,一次贴一整份 .env 也不按条数算成批
        let bulk = !["input.", "schedule."].contains { event.type.hasPrefix($0) }
        // 整条事件合用一份额度,重来的那一遍也不另给
        let allowance = Self.eventAllowance()
        return await settled { await self.maskOnce(safe, keys: external, bulk: bulk, allowance: allowance) }
    }

    private static func cleaned(_ event: SourceEvent) -> SourceEvent {
        SourceEvent(id: event.id, type: event.type, subject: event.subject, summary: EntryEventText.foreign(event.summary),
                    body: event.body.mappingStrings(keys: true, EntryEventText.foreign), link: event.link,
                    occurredAt: event.occurredAt)
    }

    private func maskOnce(_ event: SourceEvent, keys: Bool, bulk: Bool, allowance: Allowance) async -> SourceEvent {
        SourceEvent(id: event.id, type: event.type, subject: event.subject,
                    summary: await mask(event.summary, bulk: bulk, allowance: allowance, caching: false, byCount: bulk),
                    body: await mask(event.body, keys: keys, bulk: bulk, allowance: allowance), link: event.link,
                    occurredAt: event.occurredAt)
    }

    private func mask(_ value: JSON, keys: Bool, bulk: Bool, allowance: Allowance) async -> JSON {
        switch value {
        case .string(let text):
            return .string(await mask(text, bulk: bulk, allowance: allowance, caching: false, byCount: bulk))
        case .array(let values):
            var masked: [JSON] = []
            for value in values { masked.append(await mask(value, keys: keys, bulk: bulk, allowance: allowance)) }
            return .array(masked)
        case .object(let fields):
            var masked: [String: JSON] = [:]
            for (key, value) in fields.sorted(by: { $0.key < $1.key }) {
                let name = keys ? await mask(key, bulk: bulk, allowance: allowance, caching: false, byCount: bulk) : key
                masked[name] = await mask(value, keys: keys, bulk: bulk, allowance: allowance)
            }
            return .object(masked)
        case .null, .bool, .number:
            return value
        }
    }
}
