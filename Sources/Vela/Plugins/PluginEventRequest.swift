import EventCore
import Foundation

/// /events 的一个 POST 正文:报事或回结果(插件设计接口第 2 节)。纯函数,不碰网络。
/// 有 `id` 是报事,有 `action` 是回结果,两个只能有一个;别的字段忽略,将来加字段时新插件装在旧 Vela 上还能用。
enum PluginEventRequest: Sendable, Equatable {
    case report(Report)
    case result(number: String, ok: Bool, content: String)

    struct Report: Sendable, Equatable {
        /// 服务给的编号:同一件事重发时不变
        let id: String
        let content: String
        let meta: JSON?
        let occurredAt: Date?

        /// 变成事件(d.3)。编号带上插件名:所有插件的来源都是 plugin,不加前缀两个插件会撞编号。
        /// 摘要只放插件名:它会当标签与任务的标题,在围栏外面,不能放外来的字。
        /// `occurredAt` 晚于收到时刻的按收到的算;`timed` 记下服务有没有说发生时刻
        func event(plugin: String, instruction: String, receivedAt: Date) -> SourceEvent {
            var payload: [String: JSON] = ["content": .string(content)]
            payload["meta"] = meta
            var body: [String: JSON] = [
                "name": .string(plugin), "instruction": .string(instruction), "payload": .object(payload),
            ]
            if occurredAt != nil { body["timed"] = .bool(true) }
            return SourceEvent(id: "\(plugin)/\(id)", type: "plugin.\(plugin)", summary: plugin, body: .object(body),
                               occurredAt: min(occurredAt ?? receivedAt, receivedAt).timeIntervalSince1970)
        }
    }

    static let maxIDLength = 200

    /// 不合规回 400,正文写哪里不对
    static func parse(_ body: Data) -> Result<PluginEventRequest, WebhookResponse> {
        guard case .object(let fields)? = try? JSONDecoder().decode(JSON.self, from: body) else {
            return refuse("正文要是一个 JSON 对象")
        }
        switch (fields["id"], fields["action"]) {
        case (let id?, nil): return report(id, fields)
        case (nil, let action?): return result(action, fields)
        default: return refuse("id(报事)和 action(回结果)要有且只有一个")
        }
    }

    private static func report(_ id: JSON, _ fields: [String: JSON]) -> Result<PluginEventRequest, WebhookResponse> {
        guard case .string(let id) = id, (1...maxIDLength).contains(id.count),
              !id.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            return refuse("id 要是 1 到 \(maxIDLength) 个字的字符串,不许有控制字符")
        }
        guard case .string(let content)? = fields["content"],
              !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return refuse("content 要是非空的字符串")
        }
        let meta: JSON?
        switch fields["meta"] {
        case nil, .null?: meta = nil
        case .object(let object)?: meta = .object(object)
        default: return refuse("meta 要是一个 JSON 对象")
        }
        var occurredAt: Date?
        if let value = fields["occurredAt"], value != .null {
            guard case .string(let text) = value, let date = instant(text) else {
                return refuse("occurredAt 要是带时区的 ISO 8601 时刻,例如 2026-12-25T12:30:00+08:00")
            }
            occurredAt = date
        }
        return .success(.report(Report(id: id, content: content, meta: meta, occurredAt: occurredAt)))
    }

    private static func result(_ action: JSON, _ fields: [String: JSON]) -> Result<PluginEventRequest, WebhookResponse> {
        guard case .string(let number) = action, !number.isEmpty else { return refuse("action 要是领到的那个动作号") }
        guard case .bool(let ok)? = fields["ok"] else { return refuse("ok 要是 true 或 false") }
        guard case .string(let content)? = fields["content"] else { return refuse("content 要是字符串") }
        return .success(.result(number: number, ok: ok, content: content))
    }

    /// 带不带小数秒都认
    private static func instant(_ text: String) -> Date? {
        (try? Date.ISO8601FormatStyle().parse(text))
            ?? (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
    }

    private static func refuse(_ message: String) -> Result<PluginEventRequest, WebhookResponse> {
        .failure(WebhookResponse(status: 400, message: message))
    }
}
