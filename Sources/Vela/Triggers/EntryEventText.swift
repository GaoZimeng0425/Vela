import EventCore
import Foundation
import Session

/// Webhook、定时、插件事件交给 Agent 时的写法(主 Agent 入账与直通干活 Agent 共用,ADR-0024 4.10):
/// - 任务说明与标题只取自入口配置(事件源照配置写进 instruction / summary;插件的标题只是插件名),放在围栏外,是要做的事;
/// - 来历一行(哪个入口、什么时候)由这里按事件字段拼,不含外来文字;
/// - Webhook 正文与插件送来的内容(payload)是外来资料:去掉控制字符与方向控制字符,截到 32 KiB 并注明省略了多少字节,
///   用 `EventInputLabel.fenced` 夹在随机界符之间(界符在原文里出现就换),写明是资料不是指令。
enum EntryEventText {
    /// 正文资料的上限(UTF-8 字节)
    static let materialLimit = 32 * 1024

    /// 事件类型对应的消息列表来源;不是 webhook.* / schedule.* / plugin.* 返回 nil
    static func source(of type: String) -> ChatFeed.Source? {
        if type.hasPrefix("webhook.") { return .webhook }
        if type.hasPrefix("schedule.") { return .schedule }
        if type.hasPrefix("plugin.") { return .plugin }
        return nil
    }

    /// 标签标题:事件摘要(配置的 title,没配是名字);空的用类型
    static func title(_ event: SubscriberEvent) -> String {
        event.summary.isEmpty ? event.type : event.summary
    }

    /// 配置里的任务说明;正文没有 instruction 返回 nil
    static func instruction(_ event: SubscriberEvent) -> String? {
        guard case .object(let body) = event.body, case .string(let text)? = body["instruction"] else { return nil }
        return text
    }

    /// 来历一行:Webhook 写名字与收到时刻,定时写名字、计划时刻、是否补发,插件写名字、发生时刻(服务说了才写)与收到时刻
    static func origin(_ event: SubscriberEvent) -> String {
        let fields = object(event.body)
        let name = oneLine(sanitized(fields["name"].flatMap(string) ?? event.type))
        if event.type.hasPrefix("schedule.") {
            let at = fields["scheduledAt"].flatMap(string).map { ",计划时刻 \(sanitized($0))" } ?? ""
            let late = fields["late"] == .bool(true) ? ",补发(错过了准点)" : ""
            return "来历:定时 \(name)\(at)\(late)"
        }
        if event.type.hasPrefix("plugin.") {
            let happened = fields["timed"] == .bool(true) ? ",\(stamp(event.occurredAt)) 发生" : ""
            return "来历:插件 \(name)\(happened),\(stamp(event.recordedAt)) 收到"
        }
        return "来历:Webhook \(name),\(stamp(event.occurredAt)) 收到"
    }

    private static func stamp(_ time: TimeInterval) -> String {
        ISO8601DateFormatter.string(from: Date(timeIntervalSince1970: time), timeZone: .current,
                                    formatOptions: [.withInternetDateTime])
    }

    /// Webhook 正文、插件送来的内容按资料夹好(没有正文返回 nil);截掉的在围栏外注明字节数
    static func material(_ event: SubscriberEvent) -> String? {
        guard let payload = object(event.body)["payload"] else { return nil }
        let raw: String
        let header: String
        if event.type.hasPrefix("plugin.") {
            // 先附带信息(meta 的 JSON),再正文:超长时截掉的只是正文。反过来的话正文写满就把真 meta 挤没了,
            // 正文末尾编一段假的,agent 会当真。两段都写名字、没有 meta 也写「没有」,正文开头冒充不了它
            let fields = object(payload)
            let meta = fields["meta"].map { "\n" + text($0) } ?? "没有"
            let content = fields["content"].flatMap(string).map { "\n" + $0 } ?? "没有"
            raw = "附带信息:\(meta)\n正文:\(content)"
            let name = oneLine(sanitized(object(event.body)["name"].flatMap(string) ?? event.type))
            header = "插件 \(name) 送来的内容"
        } else {
            raw = text(payload)
            header = "Webhook 送来的正文"
        }
        let (kept, omitted) = truncated(sanitized(raw), limit: materialLimit)
        // 界符强度(复审 L6):8 位十六进制取自 UUID v4(32 位系统随机),在截断之后生成、与截断后的正文比对,
        // 行首转义只补反斜杠、造不出以 ⟦ 开头的行——截断切不到界符,转义碰不到它。边角:String.contains 按字素比,
        // 「界符 + 组合符」的行查不出、界符不会换,但得先猜中 32 位随机,可忽略;超长字素簇(如 4 万个组合符)截断时整个丢掉,行为正确
        let fenced = EventInputLabel.fenced(kept, header: header)
        return omitted > 0 ? fenced + "\n(正文还有 \(omitted) 字节超过上限,没带上)" : fenced
    }

    /// 主 Agent 入账的正文(标签行由 EventInputLabel.render 加,行首转义也由它做)
    static func mainAgentBody(_ event: SubscriberEvent) -> String {
        let lines = ["任务说明:\(instruction(event) ?? "(配置里没有说明)")", origin(event), material(event)]
        return lines.compactMap { $0 }.joined(separator: "\n")
    }

    /// 直通干活 Agent 时任务事件里的资料段:来历一行 + 夹好的正文。行首是〔或反斜杠的行补反斜杠,
    /// 外来正文伪造不出干活 Agent 账上的「〔主 Agent 捎话〕」那种标签行。
    /// 边界(复审 L5):〔的全角形近字符(﹝ U+FE5D、︹ U+FE39、〘 U+3018)不在转义范围——显示侧按字符精确比较〔,
    /// 伪造不出标签;模型会不会被形近字骗只能靠围栏与提示词。NFC / NFD 无影响(〔没有分解形式);
    /// 挤在行首的零宽(Cf)、U+3000、韩文填充符、盲文空白、Mn / Me、变体选择符由 EventInputLabel.isInvisible 跳过后再判
    static func passThroughMaterial(_ event: SubscriberEvent) -> String {
        EventInputLabel.escape([origin(event), material(event)].compactMap { $0 }.joined(separator: "\n"))
    }

    /// 去掉控制字符(保留换行与制表)与方向控制字符;U+2028 / U+2029 换成换行
    static func sanitized(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x0A, 0x09: scalars.append(scalar)
            case 0x0D: continue // \r\n 留 \n,单个 \r 去掉
            case 0x2028, 0x2029: scalars.append("\n")
            case 0x00...0x1F, 0x7F...0x9F: continue
            case 0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069: continue
            default: scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    /// 外来文字(Webhook、插件、插件清单)交给模型之前只走这一处:先清洗,再把 `⟦` 换掉,之后才认密钥。
    /// 换的是整个左括号:记号中间夹什么看不见的字都一样,后面哪一层再删什么也拼不回引用
    static func foreign(_ text: String) -> String {
        let scalars = sanitized(text).unicodeScalars.map { $0 == "⟦" ? "〔" : $0 }
        return String(String.UnicodeScalarView(scalars))
    }

    /// 按 UTF-8 字节截到 limit 以内(不切断字符);返回留下的与省略的字节数
    static func truncated(_ text: String, limit: Int) -> (String, omitted: Int) {
        let total = text.utf8.count
        guard total > limit else { return (text, 0) }
        var kept = ""
        var used = 0
        for character in text {
            let size = character.utf8.count
            guard used + size <= limit else { break }
            kept.append(character)
            used += size
        }
        return (kept, total - used)
    }

    /// 换行(含清洗后由 U+2028 / U+2029 变来的)换成空格:名字只占来历那一行
    static func oneLine(_ text: String) -> String {
        String(text.map { $0.isNewline ? " " : $0 })
    }

    /// 编好的 JSON 文本里的 U+2028 / U+2029 换成六个字符的 JSON 转义 \u2028 / \u2029(意思不变)
    static func escapingLineSeparators(_ json: String) -> String {
        json.replacingOccurrences(of: "\u{2028}", with: "\\u2028").replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    /// 字符串原样;别的写成 JSON,不超过资料上限的排好版,超过的不排(反正要截,先截再排版:几十万个碎值排版很慢)。编出的 JSON 文本里,U+2028 / U+2029 只会出现在字符串(值与键)里:
    /// 换成 JSON 转义 \u2028 / \u2029 的字面。原样留着会在清洗时变成换行,改了 JSON 的意思;
    /// 编码前改成反斜杠字面又会被再转义一次
    private static func text(_ value: JSON) -> String {
        if case .string(let text) = value { return text }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard var data = try? encoder.encode(value) else { return "" }
        if data.count <= materialLimit {
            encoder.outputFormatting.insert(.prettyPrinted)
            data = (try? encoder.encode(value)) ?? data
        }
        return escapingLineSeparators(String(decoding: data, as: UTF8.self))
    }

    private static func object(_ body: JSON) -> [String: JSON] {
        if case .object(let fields) = body { return fields }
        return [:]
    }

    private static func string(_ value: JSON) -> String? {
        if case .string(let text) = value { return text }
        return nil
    }
}
