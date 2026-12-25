import Foundation
import Plugins

/// 两个 HTTP 入口收到的正文:解码之前的那道(层数怎么数见 `Plugins` 里的 `JSONDepth`)
extension JSONDepth {
    /// 要拦下的回应;nil = 可以去解码
    static func refusal(for data: Data) -> WebhookResponse? {
        if data.contains(0) { return WebhookResponse(status: 400, message: "正文要用 UTF-8,里面不能有 0x00 字节") }
        guard isTooDeep(data) else { return nil }
        return WebhookResponse(status: 400, message: "JSON 嵌套超过 \(limit) 层")
    }
}
