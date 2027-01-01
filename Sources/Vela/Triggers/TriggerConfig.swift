import EventCore
import Foundation
import Session

/// Webhook 与定时两个入口的配置(ADR-0024 4.10 第 3 条):`~/.vela/triggers.json`。
/// 每一项带一段固定的任务说明——路由表把它直通干活 Agent 时,它就是任务说明(4.10 第 6 条)。
/// 要停掉某个 webhook、定时,去掉这一项,不靠删它的路由(4.5 第 7 条)。
///
/// ```jsonc
/// {
///   "port": 47800,                       // 可省;Webhook 只监听 127.0.0.1 的这个端口
///   "hosts": ["xxx.ngrok.app"],          // 可省;隧道转来的请求 Host 是这些域名时也认(默认只认 127.0.0.1、localhost)
///   "webhooks": [
///     { "name": "github", "title": "GitHub", "instruction": "看看这次推送要不要处理", "secret": "至少 16 个字符,或 ${keychain}" }
///   ],
///   "schedules": [
///     { "name": "brief", "title": "早报", "instruction": "整理今天的日程", "at": "09:00", "weekdays": [1, 2, 3, 4, 5] },
///     { "name": "inbox", "instruction": "看一眼收件箱", "every": "30m" },
///     { "name": "call", "instruction": "提醒回电话", "at": "15:00", "date": "2026-12-27" }  // 只响这一次
///     { "name": "dream", "at": "03:00" }   // 内置的梦境(ADR-0068):只能写 at 与 paused,不写就是每天 03:00
///     // 每一项另可带 "paused": true(暂停)、"by": "agent"(Vela 建的或改过,程序写的)
///   ]
/// }
/// ```
/// 名字:小写字母、数字、`-`、`_`,以字母或数字开头,最长 32;同类里不重名。事件类型是 `webhook.<名>` / `schedule.<名>`。
/// 认不得的字段一律算错(拼错的 `weekday` 不能悄悄变成「每天」)。
struct TriggerConfig: Sendable, Equatable {
    static let defaultPort: UInt16 = 47800
    /// 两个入口在路由表里的节点 id(2026-12-14 拍板),也是 hub 给它们的事件盖的来源
    static let webhookEntry = "webhook"
    static let scheduleEntry = "schedule"

    var port: UInt16 = defaultPort
    /// 额外认的 Host(主机名,可带 :端口;已转小写)
    var hosts: [String] = []
    var webhooks: [WebhookTrigger] = []
    /// 用户与 Vela 建的定时;内置的梦境另放,不在这里
    var schedules: [ScheduleTrigger] = []
    /// 内置的梦境(ADR-0068 第 6 条):总是有,只能改时刻、暂停;文件里没写就是每天 03:00
    var dream = ScheduleTrigger.dream

    /// 到点要响的全部:建的加内置的
    var allSchedules: [ScheduleTrigger] { schedules + [dream] }

    /// 没有文件时的配置:没有任何 webhook、定时
    static let empty = TriggerConfig()

    /// 交给路由校验的入口清单(TaskRouteRules 规则 4):两个入口节点各自产出的事件类型
    var entryTypes: [String: [String]] {
        [Self.webhookEntry: webhooks.map(\.eventType),
         Self.scheduleEntry: schedules.map(\.eventType)]
    }
}

/// 一个 webhook:`POST /webhook/<名>`,正文用 secret 做 HMAC-SHA256 验签。
/// 打印(日志、测试失败信息、调试器、反射)时密钥一律遮住,长度也不露
struct WebhookTrigger: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let name: String
    let title: String?
    let instruction: String
    let key: WebhookKey

    var eventType: String { "webhook.\(name)" }

    var description: String {
        "WebhookTrigger(name: \(name), title: \(title ?? "nil"), instruction: \(instruction), secret: 已遮住)"
    }

    var debugDescription: String { description }

    var customMirror: Mirror {
        Mirror(self, children: ["name": name, "title": title as Any, "instruction": instruction, "secret": "已遮住"],
               displayStyle: .struct)
    }
}

/// 一个定时项
struct ScheduleTrigger: Sendable, Equatable {
    let name: String
    var title: String?
    var instruction: String
    var spec: ScheduleSpec
    /// 暂停:不交给定时源(ADR-0046)
    var paused = false
    /// Vela 建的或改过内容(文件里 `"by": "agent"`);否则是用户自己写的
    var byAgent = false

    /// 梦境的不叫 `schedule.dream`:`schedule.*` 都送主 Agent,它也会被叫醒
    var eventType: String { isBuiltin ? DreamNode.dueType : "schedule.\(name)" }

    /// 内置的:名字留着,别的定时不能用;错过多久都补
    var isBuiltin: Bool { name == Self.dreamName }

    static let dreamName = "dream"
    static let dream = ScheduleTrigger(name: dreamName, title: "梦境", instruction: "整理昨天的聊天记录:写一篇当天的小结,更新长期记忆",
                                       spec: .daily(hour: 3, minute: 0, weekdays: []))
}

// MARK: - 解析与校验

extension TriggerConfig {
    static let minimumSecretLength = 16
    /// 端口许写的范围(设置页的表单与解析共用,ADR-0035)
    static let portRange = 1024...65535
    static let portProblem = "port 要是 \(portRange.lowerBound)–\(portRange.upperBound) 之间的整数"

    /// 解析一份配置文本;有任何问题返回问题清单(整份不采用,不逐项挑;错处一次报全)
    static func parse(_ data: Data) -> Result<TriggerConfig, TriggerConfigErrors> {
        let root: JSON
        do {
            root = try JSONDecoder().decode(JSON.self, from: data)
        } catch {
            return .failure(TriggerConfigErrors(["不是合法的 JSON"]))
        }
        guard case .object(let object) = root else { return .failure(TriggerConfigErrors(["最外层要是一个对象 {…}"])) }
        var reader = FieldReader()
        reader.unknownKeys(object, allowed: ["port", "hosts", "webhooks", "schedules"], at: "最外层")
        var config = TriggerConfig()
        if let port = object["port"] {
            if case .number(let value) = port, value == value.rounded(), (Double(portRange.lowerBound)...Double(portRange.upperBound)).contains(value) {
                config.port = UInt16(value)
            } else {
                reader.problems.append(portProblem)
            }
        }
        config.hosts = reader.hosts(object["hosts"])
        config.webhooks = reader.items(object["webhooks"], key: "webhooks", allowed: ["name", "title", "instruction", "secret"]) { item, at, reader in
            let common = reader.common(item, at: at)
            let key = reader.key(item["secret"], at: at)
            guard let common, let key else { return nil }
            return WebhookTrigger(name: common.name, title: common.title, instruction: common.instruction, key: key)
        }
        config.schedules = reader.items(object["schedules"], key: "schedules",
                                        allowed: ["name", "title", "instruction", "at", "weekdays", "every", "date", "paused",
                                                  "by"]) { item, at, reader in
            if item["name"] == .string(ScheduleTrigger.dreamName) {
                if let dream = reader.dream(item, at: at) { config.dream = dream }
                return nil
            }
            let common = reader.common(item, at: at)
            let spec = reader.spec(item, at: at)
            let paused = reader.paused(item["paused"], at: at)
            let byAgent = reader.byAgent(item["by"], at: at)
            guard let common, let spec, let paused, let byAgent else { return nil }
            return ScheduleTrigger(name: common.name, title: common.title, instruction: common.instruction, spec: spec,
                                   paused: paused, byAgent: byAgent)
        }
        return reader.problems.isEmpty ? .success(config) : .failure(TriggerConfigErrors(reader.problems))
    }

    /// hosts 里一项的写法:LDH 主机名——1–253 个字符,点分的每段 1–63 个 ASCII 字母、数字或 -,不以 - 开头或结尾;
    /// 最后一段不能全是数字(纯数字主机名、IP 字面量都不收);可带 :端口(1–65535,不写前导零)
    static func isValidHost(_ entry: String) -> Bool {
        guard entry.allSatisfy(\.isASCII), let (host, port) = WebhookRequest.splitHost(entry) else { return false }
        if port != nil, let colon = entry.lastIndex(of: ":"), entry[entry.index(after: colon)...].hasPrefix("0") { return false }
        guard (1...253).contains(host.count) else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        let wellFormed = labels.allSatisfy { label in
            (1...63).contains(label.count) && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
        }
        guard wellFormed, let last = labels.last, !last.allSatisfy(\.isNumber) else { return false }
        return true
    }

    /// 名字的写法:1–32 个小写字母、数字、- 或 _,以字母或数字开头
    static func isValidName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, (1...32).contains(name.unicodeScalars.count) else { return false }
        let lowerOrDigit = { (c: Unicode.Scalar) in ("a"..."z").contains(c) || ("0"..."9").contains(c) }
        return lowerOrDigit(first) && name.unicodeScalars.allSatisfy { lowerOrDigit($0) || TaskDispatchReceipt.idPunctuation.contains(Character($0)) }
    }
}

/// 一份配置的全部问题
struct TriggerConfigErrors: Error, Equatable {
    let problems: [String]

    init(_ problems: [String]) {
        self.problems = problems
    }
}

extension ScheduleSpec {
    /// 从时间表那几个字段读(定时工具与请求事件用),规则与读文件同一套
    static func parse(_ fields: [String: JSON], at: String) -> Result<ScheduleSpec, TriggerConfigErrors> {
        var reader = FieldReader()
        if let spec = reader.spec(fields, at: at), reader.problems.isEmpty { return .success(spec) }
        return .failure(TriggerConfigErrors(reader.problems))
    }
}

/// 设置页保存入口配置没成的原因(ADR-0035)。与 MCP server 的定义、钩子规则、agent 配置的保存共用同一个类型
/// (`ConfigFileSaveError`,ADR-0038);这里的 `refused` 除了写出来的文本有错,还含「当前路由表接不住新入口」
typealias TriggerConfigSaveError = ConfigFileSaveError

/// 逐字段读、攒问题:一项里某个字段错了照样查其余字段,一次把错处都报出来。
/// 文件里写的字(字段名、名字)进提示前先收拾:名字只在写法合法时带出;字段名去控制字符、截到 32 个字符
private struct FieldReader {
    var problems: [String] = []

    mutating func unknownKeys(_ object: [String: JSON], allowed: Set<String>, at: String) {
        for key in object.keys.sorted() where !allowed.contains(key) {
            problems.append("\(at) 有认不得的字段「\(Self.printable(key))」(只认 \(allowed.sorted().joined(separator: "、")))")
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
            if case .string(let name)? = item["name"], TriggerConfig.isValidName(name) {
                at += "(\(name))"
                if !names.insert(name).inserted { problems.append("\(key) 里名字「\(name)」重复了") }
            }
            unknownKeys(item, allowed: allowed, at: at)
            if let parsed = read(item, at, &self) { result.append(parsed) }
        }
        return result
    }

    /// hosts:可省;写了是主机名字符串的数组,每项各查各的(错的只报位置,不回显内容)
    mutating func hosts(_ value: JSON?) -> [String] {
        guard let value else { return [] }
        guard case .array(let array) = value else {
            problems.append("hosts 要是字符串数组 […]")
            return []
        }
        var result: [String] = []
        for (index, element) in array.enumerated() {
            if case .string(let text) = element, TriggerConfig.isValidHost(text) {
                result.append(text.lowercased())
            } else {
                problems.append("hosts[\(index)] 要是主机名(ASCII 字母、数字、- 和 .,最长 253),可带 :端口,不含 /、空白")
            }
        }
        return result
    }

    /// 名字、标题、任务说明:三样各查各的,都对才返回
    mutating func common(_ item: [String: JSON], at: String) -> (name: String, title: String?, instruction: String)? {
        var name: String?
        if case .string(let text)? = item["name"], TriggerConfig.isValidName(text) {
            name = text
        } else {
            problems.append("\(at) 的 name 要是 1–32 个小写字母、数字、- 或 _,以字母或数字开头")
        }
        var title: String?
        var titleOK = true
        switch item["title"] {
        case nil: break
        case .string(let text)? where !Self.isBlank(text): title = text
        default:
            problems.append("\(at) 的 title 要是非空字符串")
            titleOK = false
        }
        var instruction: String?
        if case .string(let text)? = item["instruction"], !Self.isBlank(text) {
            instruction = text
        } else {
            problems.append("\(at) 要有 instruction(固定的任务说明,非空字符串)")
        }
        guard let name, let instruction, titleOK else { return nil }
        return (name, title, instruction)
    }

    /// 内置的梦境:只认时刻与暂停,没写的照默认
    mutating func dream(_ item: [String: JSON], at: String) -> ScheduleTrigger? {
        let extra = Set(item.keys).subtracting(["name", "at", "paused"])
        guard extra.isEmpty else {
            problems.append("\(at) 是内置的梦境,只能写 at 与 paused")
            return nil
        }
        guard let paused = paused(item["paused"], at: at) else { return nil }
        var dream = ScheduleTrigger.dream
        dream.paused = paused
        if item["at"] != nil {
            guard let spec = spec(item, at: at) else { return nil }
            dream.spec = spec
        }
        return dream
    }

    /// 密钥:记号 `${keychain}`(真值在钥匙串里),或去掉首尾空白后至少 16 个字符(原样保存,验签用原文)
    mutating func key(_ value: JSON?, at: String) -> WebhookKey? {
        if value == .string(ConfigSecrets.mark) { return .keychain }
        if case .string(let text)? = value, text.contains(ConfigSecrets.mark) {
            problems.append("\(at) 的 secret 不能把 \(ConfigSecrets.mark) 和别的字写在一起:它代表整个密钥")
            return nil
        }
        if case .string(let text)? = value, WebhookKey.isUsable(text) {
            return .plain(text)
        }
        problems.append("\(at) 的 secret 要是字符串,去掉首尾空白后至少 \(TriggerConfig.minimumSecretLength) 个字符")
        return nil
    }

    /// 可省(= 没暂停);写了就是 true / false
    mutating func paused(_ value: JSON?, at: String) -> Bool? {
        guard let value else { return false }
        if case .bool(let flag) = value { return flag }
        problems.append("\(at) 的 paused 要是 true 或 false")
        return nil
    }

    /// 可省(= 用户自己写的);写了只认 "agent"
    mutating func byAgent(_ value: JSON?, at: String) -> Bool? {
        guard let value else { return false }
        if value == .string("agent") { return true }
        problems.append("\(at) 的 by 只认 \"agent\"")
        return nil
    }

    /// 时间表:at(可带 weekdays 或 date)与 every 二选一
    mutating func spec(_ item: [String: JSON], at: String) -> ScheduleSpec? {
        if let date = item["date"] { return once(item, date: date, at: at) }
        switch (item["at"], item["every"]) {
        case (.string(let text)?, nil):
            let time = ScheduleSpec.time(text)
            if time == nil { problems.append("\(at) 的 at 要写成「HH:mm」(如 09:00)") }
            let weekdays = weekdays(item["weekdays"], at: at)
            guard let time, let weekdays else { return nil }
            return .daily(hour: time.hour, minute: time.minute, weekdays: weekdays)
        case (nil, .string(let text)?):
            var ok = true
            if item["weekdays"] != nil {
                problems.append("\(at) 的 weekdays 只能和 at 一起用")
                ok = false
            }
            guard let minutes = ScheduleSpec.interval(text),
                  (ScheduleSpec.minimumMinutes...ScheduleSpec.maximumMinutes).contains(minutes) else {
                problems.append("\(at) 的 every 要写成「30m」或「2h」,最少 5 分钟、最多 24 小时")
                return nil
            }
            return ok ? .every(minutes: minutes) : nil
        default:
            problems.append("\(at) 要有 at(如「09:00」)或 every(如「30m」)其中一个,且是字符串")
            return nil
        }
    }

    /// 一次性:date 只能和 at 一起用,不能和 weekdays、every 一起用
    private mutating func once(_ item: [String: JSON], date: JSON, at: String) -> ScheduleSpec? {
        guard case .string(let text)? = item["at"], item["every"] == nil, item["weekdays"] == nil else {
            problems.append("\(at) 的 date 只能和 at 一起用(不能和 weekdays、every 一起)")
            return nil
        }
        let time = ScheduleSpec.time(text)
        if time == nil { problems.append("\(at) 的 at 要写成「HH:mm」(如 09:00)") }
        var day: ScheduleDay?
        if case .string(let written) = date { day = ScheduleDay(text: written) }
        if day == nil { problems.append("\(at) 的 date 要写成「yyyy-MM-dd」且是存在的日期") }
        guard let time, let day else { return nil }
        return .once(day, hour: time.hour, minute: time.minute)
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

    static func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 文件里的字进提示前:去控制字符(含换行、方向控制等格式字符、行与段分隔符 U+2028/U+2029),最多 32 个字符
    static func printable(_ text: String) -> String {
        let dropped: Set<Unicode.GeneralCategory> = [.format, .lineSeparator, .paragraphSeparator]
        let kept = text.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && !dropped.contains($0.properties.generalCategory)
        }
        let cleaned = String(String.UnicodeScalarView(kept))
        return cleaned.count > 32 ? String(cleaned.prefix(32)) + "…" : cleaned
    }
}
