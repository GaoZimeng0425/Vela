import Foundation

/// 小事不打扰:插件、Webhook 报来的事不值得说时,主 Agent 整条回复只写这个记号,当作这一轮没说话——
/// 消息列表不出这条回复、不弹通知。运行器与 `chat` 投影用的是这同一套判法
public enum SilentReply {
    public static let marker = "〔不用说〕"

    public static func isMarker(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines) == marker
    }

    /// 流式写到一半:接下去还可能正好是记号
    static func mayBecomeMarker(_ text: String) -> Bool {
        let written = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !written.isEmpty && marker.hasPrefix(written)
    }

    /// 这一轮又读进一条之后还能不能不回:读过的全是插件、Webhook 的事才能。
    /// `soFar` 为 nil 是还没读过;系统插话不算,由调用方跳过
    static func allowed(_ soFar: Bool?, reading input: String) -> Bool {
        let source = EventInputLabel.parse(input)?.source
        return (soFar ?? true) && (source == .plugin || source == .webhook)
    }
}
