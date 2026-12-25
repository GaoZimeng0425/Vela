import Foundation

/// 高危动作分三类(ADR-0025 第 9 节第 6 条)
public enum DangerKind: Sendable { case send, delete, pay }

/// 控件名词表与清洗(纯函数):中英文整词匹配,「已发送」「发送记录」「支付宝」不算
public enum DangerWords {
    private static let maxHanCharacters = 12
    private static let maxShownCharacters = 40

    public static func kind(of label: String) -> DangerKind? {
        let text = normalized(label)
        let han = text.unicodeScalars.filter(\.properties.isIdeographic).count
        if han == 0 { return englishKind(of: text) }
        return han > maxHanCharacters ? nil : chineseKind(of: text.filter { !$0.isWhitespace })
    }

    /// 上卡的名字:一行,「」换成『』,过长截断并注明。匹配用没截断的
    public static func display(_ label: String) -> String {
        let text = singleLine(label)
            .replacingOccurrences(of: "「", with: "『")
            .replacingOccurrences(of: "」", with: "』")
        guard text.count > maxShownCharacters else { return text }
        return String(text.prefix(maxShownCharacters)) + "(名字过长,只显示前 \(maxShownCharacters) 字)"
    }

    // MARK: - 清洗

    /// 换行与连续空白压成一个空格,去掉不可见与双向字符
    private static func singleLine(_ label: String) -> String {
        label.split(whereSeparator: \.isWhitespace)
            .map { word in
                String(String.UnicodeScalarView(word.unicodeScalars.filter {
                    ![.control, .format].contains($0.properties.generalCategory)
                }))
            }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// 匹配用:全半角统一、小写,去省略号与末尾计数(「删除 (3)」)
    private static func normalized(_ label: String) -> String {
        let narrow = singleLine(label)
        return (narrow.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? narrow)
            .lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: #"…|⋯|\.{3}"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s*(\(\d+\+?\)|\[\d+\+?\]|\d+\+?)\s*$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    // MARK: - 中文:可选前缀(可叠)+ 动词 + 可选宾语

    /// 长的排前面:「确认并」先于「确认」
    private static let prefixes = ["确认并", "同意并", "保存并", "确认", "确定", "仍要", "仍然", "马上", "现在", "继续", "立即",
                                   "一键", "全部", "永久", "彻底", "去"]
    private static let chineseVerbs: [(DangerKind, [String])] = [
        (.send, ["发送", "发布", "发表", "提交", "群发"]),
        (.delete, ["删除", "移除", "清除", "清空", "抹掉", "移到废纸篓", "不保存", "不存储", "放弃更改"]),
        (.pay, ["付款", "支付", "购买", "下单", "转账", "订阅"]),
    ]
    /// 是名词不是动作。只用在发消息与付款上:「删除聊天记录」「清空历史记录」正是要问的
    private static let nouns = ["记录", "历史", "设置", "时间", "内容"]
    /// 收尾是这些的,说的是一样东西而不是一个动作(「购买须知」「删除缓存的方法」「发布会邀请」),三类都不算
    private static let nounTails = ["方式", "说明", "须知", "规范", "方法", "邀请", "指南", "教程", "会"]
    /// 动词后面跟的宾语超过这么多字的是一句话,不是按钮
    private static let maxObjectCharacters = 8

    private static func chineseKind(of text: String) -> DangerKind? {
        if text.hasPrefix("已") || text.hasSuffix("者") || (text.hasSuffix("中") && !text.hasSuffix("选中")) { return nil }
        if ["订阅号", "删除线"].contains(where: text.contains) { return nil }
        // 「支付宝」是名字:去掉它,剩下的还说要付才算(「使用支付宝付款」)
        if text.contains("支付宝") {
            let others = text.replacingOccurrences(of: "支付宝", with: "")
            let pays = chineseVerbs.contains { $0.0 == .pay && $0.1.contains(where: others.contains) }
            return pays && !(nounTails + nouns).contains(where: others.hasSuffix) ? .pay : nil
        }
        var rest = Substring(text)
        while let prefix = prefixes.first(where: { rest.hasPrefix($0) }) { rest = rest.dropFirst(prefix.count) }
        let matched = chineseVerbs.lazy.compactMap { kind, verbs in
            verbs.first(where: { rest.hasPrefix($0) }).map { (kind: kind, object: rest.dropFirst($0.count)) }
        }.first
        guard let (kind, object) = matched, object.count <= maxObjectCharacters,
              !nounTails.contains(where: object.hasSuffix) else { return nil }
        return kind != .delete && nouns.contains(where: text.contains) ? nil : kind
    }

    // MARK: - 英文:按词比,只看开头两个词

    private static let englishVerbs: [String: DangerKind] = [
        "send": .send, "post": .send, "publish": .send, "submit": .send,
        "delete": .delete, "remove": .delete, "erase": .delete, "discard": .delete,
        "pay": .pay, "buy": .pay, "purchase": .pay, "checkout": .pay, "subscribe": .pay, "transfer": .pay,
    ]
    private static let englishPhrases: [String: DangerKind] = [
        "don't save": .delete, "empty trash": .delete, "move to trash": .delete, "move to bin": .delete,
        "place order": .pay, "place your order": .pay, "complete purchase": .pay, "clear all": .delete, "empty bin": .delete,
    ]
    private static let modifiers: Set<String> = ["confirm", "permanently", "yes"]
    private static let nounFollowers: Set<String> = ["history", "status", "settings", "options", "failed"]

    private static func englishKind(of text: String) -> DangerKind? {
        var words = text.split { !$0.isLetter && $0 != "'" }.map(String.init)[...]
        if let first = words.first, modifiers.contains(first) { words = words.dropFirst() }
        if let kind = englishPhrases[words.joined(separator: " ")] { return kind }
        guard let verb = words.first, let kind = englishVerbs[verb] else { return nil }
        let following = Array(words.dropFirst())
        if let next = following.first, nounFollowers.contains(next) { return nil }
        return following == ["to", "back"] ? nil : kind
    }
}
