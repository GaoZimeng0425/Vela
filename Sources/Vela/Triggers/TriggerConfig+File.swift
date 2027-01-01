import EventCore
import Foundation

extension TriggerConfig {
    /// 写成配置文件的文本(设置页保存用,ADR-0035):字段与手写的写法同一套,读回来是同一份配置。
    /// 键按字母排。`title` 没配、`weekdays` 是空(每天)、`port` 是默认值、`hosts` 是空的都不写,与「可省」同一个口径;
    /// 两个清单总是写出来(空的写 `[]`),手改时看得出结构。`every` 能整除小时的写「2h」,其余写「30m」。
    static func fileData(_ config: TriggerConfig) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(File(config))
    }

    /// 这份配置写成文件、读回来有没有问题;空 = 能保存。只查文件这一层(写法、名字、密钥长度、时间表),
    /// 表单里边填边查用的就是它;当前路由表接不接得住要到保存时才查(那一层要读路由表)。
    /// 问题原文照读的那一套(「webhooks[0](ci) 的 secret 要是…」),下标是它在清单里的位置。
    static func fileProblems(_ config: TriggerConfig) -> [String] {
        // 明文恰好等于记号的,写成文件再读回来就成了「在钥匙串里」,下面那一遍看不出来
        let marked = config.webhooks.filter { if case .plain(ConfigSecrets.mark) = $0.key { true } else { false } }
        guard marked.isEmpty else {
            return marked.map { "\($0.name) 的密钥不能填 \(ConfigSecrets.mark):那是「在钥匙串里」的记号,要填密钥本身" }
        }
        guard !config.schedules.contains(where: \.isBuiltin) else { return ["「\(ScheduleTrigger.dreamName)」是内置的梦境的名字,换一个"] }
        guard let data = try? fileData(config) else { return ["配置写不成文件"] }
        if case .failure(let errors) = parse(data) { return errors.problems }
        return []
    }
}

/// 文件的形状:可省的写成可选,nil 不进 JSON
private struct File: Encodable {
    let port: UInt16?
    let hosts: [String]?
    let webhooks: [FileWebhook]
    let schedules: [FileSchedule]

    init(_ config: TriggerConfig) {
        port = config.port == TriggerConfig.defaultPort ? nil : config.port
        hosts = config.hosts.isEmpty ? nil : config.hosts
        webhooks = config.webhooks.map(FileWebhook.init)
        // 梦境和默认的一样就不写
        schedules = (config.dream == .dream ? config.schedules : config.allSchedules).map(FileSchedule.init)
    }
}

private struct FileWebhook: Encodable {
    let name: String
    let title: String?
    let instruction: String
    let secret: String

    init(_ trigger: WebhookTrigger) {
        name = trigger.name
        title = trigger.title
        instruction = trigger.instruction
        secret = switch trigger.key {
        case .plain(let secret): secret
        case .keychain: ConfigSecrets.mark
        }
    }
}

private struct FileSchedule: Encodable {
    let trigger: ScheduleTrigger

    init(_ trigger: ScheduleTrigger) {
        self.trigger = trigger
    }

    private enum CodingKeys: String, CodingKey {
        case name, title, instruction, paused, by
    }

    func encode(to encoder: any Encoder) throws {
        try ScheduleTimeFields(trigger.spec).encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(trigger.name, forKey: .name)
        if !trigger.isBuiltin {
            try container.encodeIfPresent(trigger.title, forKey: .title)
            try container.encode(trigger.instruction, forKey: .instruction)
        }
        if trigger.paused { try container.encode(true, forKey: .paused) }
        if trigger.byAgent { try container.encode("agent", forKey: .by) }
    }
}

/// 时间表在文件与请求事件里的那几个字段
struct ScheduleTimeFields: Encodable {
    var at: String?
    var weekdays: [Int]?
    var every: String?
    var date: String?

    init(_ spec: ScheduleSpec) {
        switch spec {
        case .daily(let hour, let minute, let weekdays):
            at = String(format: "%02d:%02d", hour, minute)
            self.weekdays = weekdays.isEmpty ? nil : weekdays.sorted()
        case .every(let minutes):
            every = minutes % 60 == 0 ? "\(minutes / 60)h" : "\(minutes)m"
        case .once(let day, let hour, let minute):
            at = String(format: "%02d:%02d", hour, minute)
            date = day.text
        }
    }

    var json: [String: JSON] {
        var fields: [String: JSON] = [:]
        fields["at"] = at.map(JSON.string)
        fields["weekdays"] = weekdays.map { .array($0.map { .number(Double($0)) }) }
        fields["every"] = every.map(JSON.string)
        fields["date"] = date.map(JSON.string)
        return fields
    }
}
