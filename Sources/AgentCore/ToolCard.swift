import Foundation
import SessionCore

/// 工具结果可以带的一张卡(ADR-0069):标题加几行,每行有行首、正文、次要文字、按钮,卡底可以有一个按钮。
/// 只有这一种。工具只交内容,怎么画归界面;不进模型的上下文,给模型看的仍是 `ToolResult.detail`。
/// 存在工具结果事件的 `meta.card` 里;里面的字落盘前照样抹密钥(键名见 SessionCore 的 `SessionStateRedaction.cardTextKeys`)
public struct ToolCard: Sendable, Equatable, Codable {
    public enum Action: Sendable, Equatable, Codable {
        /// 替用户说一句:走打字的那个入口,该放行的照样放行
        case say(text: String)
        /// 打开系统的日历应用
        case openCalendar
    }

    public struct Button: Sendable, Equatable, Codable {
        public let title: String
        public let action: Action

        public init(title: String, action: Action) {
            self.title = title
            self.action = action
        }
    }

    public struct Row: Sendable, Equatable, Codable {
        /// 行首,如「10:00」
        public let lead: String?
        public let text: String
        /// 次要文字,如地点、到期
        public let note: String?
        public let button: Button?

        public init(lead: String? = nil, text: String, note: String? = nil, button: Button? = nil) {
            self.lead = lead.map(ToolCard.clipped)
            self.text = ToolCard.clipped(text)
            self.note = note.flatMap { $0.isEmpty ? nil : ToolCard.clipped($0) }
            self.button = button
        }
    }

    /// 最多存几行、一段字最多几个字
    public static let rowLimit = 50
    public static let textLimit = 200

    public let title: String
    public let rows: [Row]
    public let footer: Button?
    /// 超过 `rowLimit` 没存的行数
    public let dropped: Int

    /// 一行都没有就没有卡
    public init?(title: String, rows: [Row], footer: Button? = nil) {
        self.init(title: title, rows: rows, footer: footer, dropped: 0)
    }

    private init?(title: String, rows: [Row], footer: Button?, dropped: Int) {
        guard !rows.isEmpty else { return nil }
        self.title = Self.clipped(title)
        self.rows = Array(rows.prefix(Self.rowLimit))
        self.footer = footer
        self.dropped = dropped + max(0, rows.count - Self.rowLimit)
    }

    /// 相邻、标题相同的几张画成一张:行接着排,一模一样的行只留一份(同一份清单连查两次)
    public static func merged(_ cards: [ToolCard]) -> ToolCard? {
        guard cards.count > 1, let first = cards.first else { return cards.first }
        let rows = cards.flatMap(\.rows).reduce(into: [Row]()) { kept, row in
            if !kept.contains(row) { kept.append(row) }
        }
        return ToolCard(title: first.title, rows: rows, footer: cards.last?.footer, dropped: cards.map(\.dropped).max() ?? 0)
    }

    /// 写进「替你说一句」里的名字:一行、最长 60 字;去掉会和外层混的引号,与会被当成点名 skill 的 $ 那几个记号
    public static func quoted(_ name: String) -> String {
        let plain = name.filter { !"「」$＄¥￥".contains($0) }.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return "「\(plain.count > 60 ? plain.prefix(60) + "…" : plain[...])」"
    }

    private static func clipped(_ text: String) -> String {
        text.count > textLimit ? text.prefix(textLimit) + "…" : text
    }

    // MARK: - 与会话记录来回

    init?(json: JSONValue?) {
        guard let json, let data = try? JSONEncoder().encode(json), let card = try? JSONDecoder().decode(ToolCard.self, from: data) else { return nil }
        self = card
    }

    var json: JSONValue? {
        (try? JSONEncoder().encode(self)).flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
    }

    /// 会话记录里一条工具结果带的卡;没带、认不出(旧记录、以后的新写法)是 nil,照旧画一行
    public init?(recorded data: ToolResultData) {
        guard data.message.isError != true else { return nil }
        self.init(json: data.meta?["card"])
    }

    /// 接在列清单的几个工具的说明后面。手机还不画卡(ADR-0070),语音那一轮用户可能没在看屏幕,都照旧说全
    public static let listingNote = "结果会在对话窗口里列成一张卡:「打字」开的那一轮只说重点,不用把清单再抄一遍;「语音」「手机」的照旧说全。"
}
