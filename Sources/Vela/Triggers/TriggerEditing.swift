import CryptoKit
import Foundation

// 设置页表单里填的东西(ADR-0035):字段是原样的输入,保存前才拼成一份配置、按读的那一套(`TriggerConfig.parse`)校验。
// 规则只写在解析那一处,这里不另抄一份:输入不成形时放进一个肯定不合格的值,让解析照原样报出来。

/// 监听:端口与隧道放行的域名
struct ListenerDraft: Equatable {
    /// 端口输入框的原文
    var portText: String
    /// 域名输入框的原文:一行一个(逗号分隔也认)
    var hostsText: String

    init(config: TriggerConfig) {
        portText = String(config.port)
        hostsText = config.hosts.joined(separator: "\n")
    }

    /// 端口填的不是范围内的整数。端口放不进配置(UInt16),这一条只能在这里查;说法与解析那一句同一个
    var hasBadPort: Bool {
        guard let port = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)) else { return true }
        return !TriggerConfig.portRange.contains(port)
    }

    var problems: [String] {
        hasBadPort ? [TriggerConfig.portProblem] : []
    }

    /// 端口不成形时留着原来的端口(表单在那一步就存不了盘,不会把旧端口存回去)
    func applying(to config: TriggerConfig) -> TriggerConfig {
        var config = config
        if !hasBadPort, let port = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)) {
            config.port = UInt16(port)
        }
        config.hosts = Self.hosts(in: hostsText)
        return config
    }

    /// 拆出域名:按换行、逗号分开,去首尾空白,空的不要。原样带进配置,写法对不对由解析查
    static func hosts(in text: String) -> [String] {
        text.split(whereSeparator: { $0.isNewline || $0 == "," || $0 == "\u{FF0C}" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }
}

/// 一个 Webhook 的表单。`original` 是它在清单里的名字:有就是改这一条,没有(nil)就是加一条
struct WebhookDraft: Equatable {
    let original: String?
    var name: String
    /// 没填就是空串;存盘时空的算没配
    var title: String
    var instruction: String
    var secret: String

    /// 新加的密钥先给一个生成好的;想用自己编的,改掉就是。`stored`:密钥在钥匙串里时的真值,读不出来就空着等人重填
    init(existing: WebhookTrigger? = nil, stored: String? = nil) {
        original = existing?.name
        name = existing?.name ?? ""
        title = existing?.title ?? ""
        instruction = existing?.instruction ?? ""
        secret = switch existing?.key {
        case nil: WebhookSecret.generate()
        case .plain(let secret): secret
        case .keychain: stored ?? ""
        }
    }

    var trimmedTitle: String? {
        let text = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// 原位换掉清单里那一条;`original` 是 nil(新加)就接在清单末尾——哪怕名字与已有的撞了,
    /// 撞了让解析去报,不在这里悄悄顶掉别人的位置
    func applying(to config: TriggerConfig) -> TriggerConfig {
        let item = WebhookTrigger(name: name.trimmingCharacters(in: .whitespacesAndNewlines), title: trimmedTitle,
                                  instruction: instruction,
                                  secret: secret.trimmingCharacters(in: .whitespacesAndNewlines))
        var config = config
        if let original, let index = config.webhooks.firstIndex(where: { $0.name == original }) {
            config.webhooks[index] = item
        } else {
            config.webhooks.append(item)
        }
        return config
    }
}

/// 一个定时项的表单。`original` 同 `WebhookDraft`
struct ScheduleDraft: Equatable {
    enum Kind: String, CaseIterable, Identifiable {
        case daily = "每天"
        case interval = "每隔"
        case once = "一次"

        var id: String { rawValue }
    }

    enum Unit: String, CaseIterable, Identifiable {
        case minutes = "分钟"
        case hours = "小时"

        var id: String { rawValue }
    }

    let original: String?
    var name: String
    var title: String
    var instruction: String
    var kind: Kind
    var hour: Int
    var minute: Int
    /// 选中的周几(1 = 周一 … 7 = 周日);空 = 每天
    var weekdays: Set<Int>
    /// 「每隔多少」输入框的原文
    var countText: String
    var unit: Unit
    /// 「一次」的那一天
    var day: ScheduleDay
    /// 打开表单时的时间表;新加的是 nil
    private let originalSpec: ScheduleSpec?

    init(existing: ScheduleTrigger? = nil, now: Date = Date(), calendar: Calendar = .current) {
        originalSpec = existing?.spec
        day = ScheduleDay(now, calendar: calendar)
        original = existing?.name
        name = existing?.name ?? ""
        title = existing?.title ?? ""
        instruction = existing?.instruction ?? ""
        switch existing?.spec {
        case .daily(let hour, let minute, let weekdays)?:
            kind = .daily
            self.hour = hour
            self.minute = minute
            self.weekdays = weekdays
            countText = "30"
            unit = .minutes
        case .every(let minutes)?:
            kind = .interval
            unit = minutes % 60 == 0 ? .hours : .minutes
            countText = String(unit == .hours ? minutes / 60 : minutes)
            hour = 9
            minute = 0
            weekdays = []
        case .once(let day, let hour, let minute)?:
            kind = .once
            self.day = day
            self.hour = hour
            self.minute = minute
            weekdays = []
            countText = "30"
            unit = .minutes
        case nil:
            kind = .daily
            hour = 9
            minute = 0
            weekdays = []
            countText = "30"
            unit = .minutes
        }
        // 原来不是一次性的:日期默认取这个时刻下一次到的那天,换到「一次」时不落在过去
        if existing?.spec.isOnce != true,
           let next = ScheduleSpec.daily(hour: hour, minute: minute, weekdays: []).nextSlot(after: now, calendar: calendar) {
            day = ScheduleDay(next, calendar: calendar)
        }
    }

    /// 时间表改了却没有下一次(一次性的时刻已经过了):不能存。没动时间的已结束项照样能改别的
    func timeProblems(now: Date, calendar: Calendar) -> [String] {
        guard let spec, spec != originalSpec, spec.isOnce, spec.nextSlot(after: now, calendar: calendar) == nil else { return [] }
        return ["这个时刻已经过了,不会响:改成将来的时刻"]
    }

    var trimmedTitle: String? {
        let text = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// 表单上的时间表。「每隔多少」还不是一个 0 到 24 小时之间的整数时是 nil——这里拦的只是乘出来会溢出的数;
    /// 成形但不到 5 分钟、超过 24 小时的照样放进配置,由解析报出来
    var spec: ScheduleSpec? {
        switch kind {
        case .daily:
            return .daily(hour: hour, minute: minute, weekdays: weekdays)
        case .interval:
            guard let count = Int(countText.trimmingCharacters(in: .whitespacesAndNewlines)),
                  (0...ScheduleSpec.maximumMinutes).contains(count) else { return nil }
            return .every(minutes: count * (unit == .hours ? 60 : 1))
        case .once:
            return .once(day, hour: hour, minute: minute)
        }
    }

    func applying(to config: TriggerConfig) -> TriggerConfig {
        let item = ScheduleTrigger(name: name.trimmingCharacters(in: .whitespacesAndNewlines), title: trimmedTitle,
                                   instruction: instruction, spec: spec ?? .every(minutes: 0))
        var config = config
        if original == ScheduleTrigger.dreamName { // 内置的只改时刻
            config.dream.spec = item.spec
            return config
        }
        if let original, let index = config.schedules.firstIndex(where: { $0.name == original }) {
            // 表单上没有的两项照文件里此刻的:暂停、谁建的
            var replaced = item
            replaced.paused = config.schedules[index].paused
            replaced.byAgent = config.schedules[index].byAgent
            config.schedules[index] = replaced
        } else {
            config.schedules.append(item)
        }
        return config
    }
}

extension ScheduleSpec {
    /// 给人看的时间表(设置页):「每天 09:00」「周一到周五 09:00」「每 30 分钟」「每 2 小时」
    var summary: String {
        switch self {
        case .daily(let hour, let minute, let weekdays):
            "\(Self.days(weekdays)) \(String(format: "%02d:%02d", hour, minute))"
        case .every(let minutes):
            minutes % 60 == 0 ? "每 \(minutes / 60) 小时" : "每 \(minutes) 分钟"
        case .once(let day, let hour, let minute):
            "\(day.month) 月 \(day.day) 日 \(String(format: "%02d:%02d", hour, minute)) 一次"
        }
    }

    /// 周几的人话:空 = 每天;连着的写成一段「周一到周五」,几段之间用顿号分开
    private static func days(_ weekdays: Set<Int>) -> String {
        let names: [Int: String] = [1: "一", 2: "二", 3: "三", 4: "四", 5: "五", 6: "六", 7: "日"]
        guard !weekdays.isEmpty else { return "每天" }
        var ranges: [(from: Int, to: Int)] = []
        for day in weekdays.sorted() {
            if let last = ranges.last, day == last.to + 1 {
                ranges[ranges.count - 1].to = day
            } else {
                ranges.append((day, day))
            }
        }
        func day(_ number: Int) -> String { "周\(names[number] ?? String(number))" }
        return ranges.map { $0.from == $0.to ? day($0.from) : "\(day($0.from))到\(day($0.to))" }.joined(separator: "、")
    }
}

enum WebhookSecret {
    /// 新 Webhook 的密钥:32 字节系统随机数,写成 64 位十六进制
    static func generate() -> String {
        let key = SymmetricKey(size: .bits256)
        return key.withUnsafeBytes { bytes in
            Data(bytes).map { String(format: "%02x", $0) }.joined()
        }
    }
}

extension WebhookTrigger {
    /// 发送方要请求的地址:只监听本机回环地址的这个端口
    func url(port: UInt16) -> String {
        "http://127.0.0.1:\(port)/webhook/\(name)"
    }
}
