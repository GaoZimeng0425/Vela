import EventCore
import Foundation

/// Webhook 与定时两个入口的配置(ADR-0024 4.10 第 3 条):`~/.vela/triggers.json`。
/// 每一项带一段固定的任务说明——路由表把它直通干活 Agent 时,它就是任务说明(4.10 第 6 条)。
/// 要停掉某个 webhook、定时,去掉这一项,不靠删它的路由(4.5 第 7 条)。
///
/// ```jsonc
/// {
///   "port": 47800,                       // 可省;Webhook 只监听 127.0.0.1 的这个端口
///   "webhooks": [
///     { "name": "github", "title": "GitHub", "instruction": "看看这次推送要不要处理", "secret": "至少 16 个字符" }
///   ],
///   "schedules": [
///     { "name": "brief", "title": "早报", "instruction": "整理今天的日程", "at": "09:00", "weekdays": [1, 2, 3, 4, 5] },
///     { "name": "inbox", "instruction": "看一眼收件箱", "every": "30m" }
///   ]
/// }
/// ```
/// 名字:小写字母、数字、`-`、`_`,以字母或数字开头,最长 32;同类里不重名。事件类型是 `webhook.<名>` / `schedule.<名>`。
/// 认不得的字段一律算错(拼错的 `weekday` 不能悄悄变成「每天」)。
struct TriggerConfig: Sendable, Equatable {
    static let defaultPort: UInt16 = 47800

    var port: UInt16 = defaultPort
    var webhooks: [WebhookTrigger] = []
    var schedules: [ScheduleTrigger] = []

    /// 没有文件时的配置:没有任何 webhook、定时
    static let empty = TriggerConfig()

    /// 交给路由校验的入口清单(TaskRouteRules 规则 4):两个入口节点各自产出的事件类型
    var entryTypes: [String: [String]] {
        [BuiltinRoutes.webhookEntry: webhooks.map(\.eventType),
         BuiltinRoutes.scheduleEntry: schedules.map(\.eventType)]
    }
}

/// 一个 webhook:`POST /webhook/<名>`,正文用 secret 做 HMAC-SHA256 验签
struct WebhookTrigger: Sendable, Equatable {
    let name: String
    let title: String?
    let instruction: String
    let secret: String

    var eventType: String { "webhook.\(name)" }
}

/// 一个定时项
struct ScheduleTrigger: Sendable, Equatable {
    let name: String
    let title: String?
    let instruction: String
    let spec: ScheduleSpec

    var eventType: String { "schedule.\(name)" }
}

// MARK: - 解析与校验

extension TriggerConfig {
    static let minimumSecretLength = 16

    /// 解析一份配置文本;有任何问题返回问题清单(整份不采用,不逐项挑)
    static func parse(_ data: Data) -> Result<TriggerConfig, TriggerConfigErrors> {
        let root: JSON
        do {
            root = try JSONDecoder().decode(JSON.self, from: data)
        } catch {
            return .failure(TriggerConfigErrors(["不是合法的 JSON"]))
        }
        guard case .object(let object) = root else { return .failure(TriggerConfigErrors(["最外层要是一个对象 {…}"])) }
        var reader = FieldReader()
        reader.unknownKeys(object, allowed: ["port", "webhooks", "schedules"], at: "最外层")
        var config = TriggerConfig()
        if let port = object["port"] {
            if case .number(let value) = port, value == value.rounded(), (1024...65535).contains(value) {
                config.port = UInt16(value)
            } else {
                reader.problems.append("port 要是 1024–65535 之间的整数")
            }
        }
        config.webhooks = reader.items(object["webhooks"], key: "webhooks", allowed: ["name", "title", "instruction", "secret"]) { item, at, reader in
            guard let common = reader.common(item, at: at) else { return nil }
            guard case .string(let secret)? = item["secret"], secret.count >= minimumSecretLength else {
                reader.problems.append("\(at) 的 secret 要是至少 \(minimumSecretLength) 个字符的字符串")
                return nil
            }
            return WebhookTrigger(name: common.name, title: common.title, instruction: common.instruction, secret: secret)
        }
        config.schedules = reader.items(object["schedules"], key: "schedules",
                                        allowed: ["name", "title", "instruction", "at", "weekdays", "every"]) { item, at, reader in
            guard let common = reader.common(item, at: at), let spec = reader.spec(item, at: at) else { return nil }
            return ScheduleTrigger(name: common.name, title: common.title, instruction: common.instruction, spec: spec)
        }
        return reader.problems.isEmpty ? .success(config) : .failure(TriggerConfigErrors(reader.problems))
    }
}

/// 一份配置的全部问题
struct TriggerConfigErrors: Error, Equatable {
    let problems: [String]

    init(_ problems: [String]) {
        self.problems = problems
    }
}

/// 逐字段读、攒问题(一次把错处都报出来)
private struct FieldReader {
    var problems: [String] = []

    mutating func unknownKeys(_ object: [String: JSON], allowed: Set<String>, at: String) {
        for key in object.keys.sorted() where !allowed.contains(key) {
            problems.append("\(at) 有认不得的字段「\(key)」(只认 \(allowed.sorted().joined(separator: "、")))")
        }
    }

    /// 一组项:数组,每项是对象;名字同组不重名
    mutating func items<Item>(_ value: JSON?, key: String, allowed: Set<String>,
                              read: ([String: JSON], String, inout FieldReader) -> Item?) -> [Item] {
        guard let value else { return [] }
        guard case .array(let array) = value else {
            problems.append("\(key) 要是数组 […]")
            return []
        }
        var result: [Item] = []
        var names = Set<String>()
        for (index, element) in array.enumerated() {
            var at = "\(key)[\(index)]"
            guard case .object(let item) = element else {
                problems.append("\(at) 要是对象 {…}")
                continue
            }
            if case .string(let name)? = item["name"] {
                at += "(\(name))"
                if !names.insert(name).inserted { problems.append("\(key) 里名字「\(name)」重复了") }
            }
            unknownKeys(item, allowed: allowed, at: at)
            if let parsed = read(item, at, &self) { result.append(parsed) }
        }
        return result
    }

    /// 名字、标题、任务说明
    mutating func common(_ item: [String: JSON], at: String) -> (name: String, title: String?, instruction: String)? {
        var ok = true
        guard case .string(let name)? = item["name"], Self.isValidName(name) else {
            problems.append("\(at) 的 name 要是 1–32 个小写字母、数字、- 或 _,以字母或数字开头")
            return nil
        }
        var title: String?
        switch item["title"] {
        case nil: break
        case .string(let text)? where !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty: title = text
        default:
            problems.append("\(at) 的 title 要是非空字符串")
            ok = false
        }
        guard case .string(let instruction)? = item["instruction"],
              !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            problems.append("\(at) 要有 instruction(固定的任务说明,非空字符串)")
            return nil
        }
        return ok ? (name, title, instruction) : nil
    }

    /// 时间表:at(可带 weekdays)与 every 二选一
    mutating func spec(_ item: [String: JSON], at: String) -> ScheduleSpec? {
        switch (item["at"], item["every"]) {
        case (.string(let text)?, nil):
            guard let time = ScheduleSpec.time(text) else {
                problems.append("\(at) 的 at 要写成「HH:mm」(如 09:00)")
                return nil
            }
            guard let weekdays = weekdays(item["weekdays"], at: at) else { return nil }
            return .daily(hour: time.hour, minute: time.minute, weekdays: weekdays)
        case (nil, .string(let text)?):
            if item["weekdays"] != nil {
                problems.append("\(at) 的 weekdays 只能和 at 一起用")
                return nil
            }
            guard let minutes = ScheduleSpec.interval(text),
                  (ScheduleSpec.minimumMinutes...ScheduleSpec.maximumMinutes).contains(minutes) else {
                problems.append("\(at) 的 every 要写成「30m」或「2h」,最少 5 分钟、最多 24 小时")
                return nil
            }
            return .every(minutes: minutes)
        default:
            problems.append("\(at) 要有 at(如「09:00」)或 every(如「30m」)其中一个,且是字符串")
            return nil
        }
    }

    /// 可省(= 每天);写了就是 1–7 的整数组成的非空数组
    mutating func weekdays(_ value: JSON?, at: String) -> Set<Int>? {
        guard let value else { return [] }
        if case .array(let days) = value, !days.isEmpty {
            let numbers = days.compactMap { day -> Int? in
                guard case .number(let number) = day, number == number.rounded(), (1...7).contains(number) else { return nil }
                return Int(number)
            }
            if numbers.count == days.count { return Set(numbers) }
        }
        problems.append("\(at) 的 weekdays 要是 1–7 的整数组成的非空数组(1 = 周一,7 = 周日)")
        return nil
    }

    static func isValidName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, (1...32).contains(name.unicodeScalars.count) else { return false }
        let lowerOrDigit = { (c: Unicode.Scalar) in ("a"..."z").contains(c) || ("0"..."9").contains(c) }
        return lowerOrDigit(first) && name.unicodeScalars.allSatisfy { lowerOrDigit($0) || $0 == "-" || $0 == "_" }
    }
}
