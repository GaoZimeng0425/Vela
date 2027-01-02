import Foundation
import SessionCore

// MARK: - 工具目录(大脑可见的 schema)

/// 工具参数声明(原生 tool-use JSON Schema 的投影)。
public struct ToolParam: Sendable, Equatable, Codable {
    /// "string" | "number" | "boolean"(A-3 起 move_cursor 用 boolean)
    public let type: String
    public let name: String
    public let description: String
    public let required: Bool

    public init(type: String, name: String, description: String, required: Bool = true) {
        self.type = type
        self.name = name
        self.description = description
        self.required = required
    }
}

/// 一个工具的对外说明(LLM 客户端据此生成 tools 数组)。
public struct ToolSpec: Sendable, Equatable, Codable {
    public let name: String
    public let description: String
    public let parameters: [ToolParam]
    /// 执行前要不要先看最新屏幕(ADR-0026 第 7 节)。默认要:电脑动作必须基于最新观察执行;
    /// 只有显式声明「不用」的(只读工具、主 Agent 的工具)才能和别的调用排在同一步。不下发给模型
    public let needsFreshObservation: Bool
    /// 能不能和别的调用同时跑(ADR-0026 第 7 节)。默认不能;工具显式声明才可以。不下发给模型
    public let runsConcurrently: Bool
    /// 调用这个工具时在状态浮窗上出一句告知(ADR-0062):用户没看着对话窗口也知道 Vela 在做什么。
    /// 写法里 `{参数名}` 换成这次调用的参数值(换行并成空格、截到 80 字),没给的参数换成空串。
    /// 只放在不等放行的工具上——要放行的工具,卡本身就是提醒,而且告知比卡先出会说在前面。不下发给模型
    public let toast: String?
    /// 用到才加载(ADR-0026 第 23 节):定义不放在请求开头,模型用 `find_tools` 加载之后才带上
    public let deferred: Bool

    public init(name: String, description: String, parameters: [ToolParam],
                needsFreshObservation: Bool = true, runsConcurrently: Bool = false, toast: String? = nil, deferred: Bool = false) {
        self.name = name
        self.description = description
        self.parameters = parameters
        self.needsFreshObservation = needsFreshObservation
        self.runsConcurrently = runsConcurrently
        self.toast = toast
        self.deferred = deferred
    }

    var loadedOnDemand: ToolSpec {
        ToolSpec(name: name, description: description, parameters: parameters, needsFreshObservation: needsFreshObservation,
                 runsConcurrently: runsConcurrently, toast: toast, deferred: true)
    }

    private enum CodingKeys: String, CodingKey {
        case name, description, parameters, needsFreshObservation, runsConcurrently, toast, deferred
    }

    /// 后四项是后加的:旧记录(请求配置里的工具清单)没有,读回按默认
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        description = try container.decode(String.self, forKey: .description)
        parameters = try container.decode([ToolParam].self, forKey: .parameters)
        needsFreshObservation = try container.decodeIfPresent(Bool.self, forKey: .needsFreshObservation) ?? true
        runsConcurrently = try container.decodeIfPresent(Bool.self, forKey: .runsConcurrently) ?? false
        toast = try container.decodeIfPresent(String.self, forKey: .toast)
        deferred = try container.decodeIfPresent(Bool.self, forKey: .deferred) ?? false
    }

    /// 默认值不写:工具清单都是默认时,落盘的样子与加这几项之前一样
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(description, forKey: .description)
        try container.encode(parameters, forKey: .parameters)
        if !needsFreshObservation { try container.encode(false, forKey: .needsFreshObservation) }
        if runsConcurrently { try container.encode(true, forKey: .runsConcurrently) }
        try container.encodeIfPresent(toast, forKey: .toast)
        if deferred { try container.encode(true, forKey: .deferred) }
    }

    /// 把 `toast` 写法里的 `{参数名}` 换成这次调用的参数值(字符串原样,数字与布尔也写成字;换行并成空格、截到 80 字),没给的换成空串
    public static func toastText(_ written: String, for call: ToolCall) -> String {
        var text = ""
        var rest = Substring(written)
        while let open = rest.firstIndex(of: "{"), let close = rest[open...].firstIndex(of: "}") {
            text += rest[..<open]
            if let value = call.arguments[String(rest[rest.index(after: open)..<close])] {
                text += Self.toastValue(value)
            }
            rest = rest[rest.index(after: close)...]
        }
        return text + rest
    }

    /// 参数值进告知的一行写法(字符串、数字、布尔都写成字;别的给空串)
    private static func toastValue(_ value: JSONValue) -> String {
        let flat = (value.stringValue ?? "").split(whereSeparator: \.isNewline).joined(separator: " ")
        return flat.count > toastLimit ? String(flat.prefix(toastLimit - 1)) + "…" : flat
    }

    /// 告知里一个参数值最多几个字
    private static let toastLimit = 80
}

// MARK: - 调用与结果

/// 动作效果分档(统一效果词表,票 A-1):重试语义只活在这一处。
/// 各模块的结果枚举在边界上映射进来;`ToolResult.ok` 与之保持一致。
public enum ActionEffect: Sendable, Equatable, Codable {
    /// 已验证生效(读回比对 / 焦点核实 / 退出码确认)
    case confirmed
    /// 已投递未验证(API 成功但无回执)——不可当作失败盲目重试
    case delivered
    /// 结果未知,动作可能已入队——禁止盲目重试(补一次 = 双击/双插)
    case uncertain
    /// 投递前拒绝或确定未投递——可换法安全重试
    case rejected
    /// 执行前被拦下,这个调用根本没有执行(连环预算、前台守卫、一步只做一个会改屏幕的动作、同参数重复);
    /// 与「跑了但失败」分开:空转识别按它数「连着被拦」的步数,满了提前收口(ADR-0024 4.4 第 8 条、ADR-0026 第 8 节)
    case refused

    /// 回喂模型的效果标签(票 A-2:重试语义直接说给模型听)。
    /// confirmed 不标——detail 本身就是成功陈述,不烧 token。
    public var modelTag: String? {
        switch self {
        case .confirmed: return nil
        case .delivered: return "[已发送·无回执:下一轮观察确认后再决定,重复会双击/双插]"
        case .uncertain: return "[可能已生效:勿盲目重试,先看下一轮观察,重复有双击/双插风险]"
        case .rejected: return "[未投递:可换法重试]"
        case .refused: return "[未执行:这个调用没有被执行]"
        }
    }
}

/// 模型发起的一次工具调用(原生 tool-use 的中立投影;id 回放时必须原样带回)。
public struct ToolCall: Sendable, Equatable, Codable {
    public let id: String
    public let name: String
    /// 参数对象(非法 JSON 由客户端降级为空对象,工具按缺参报错)
    public let arguments: JSONValue

    public init(id: String, name: String, arguments: JSONValue = .object([:])) {
        self.id = id
        self.name = name
        self.arguments = arguments
    }

    /// 便捷构造(测试/本地合成调用):全部参数按字符串。
    public init(id: String = "", name: String, args: [String: String]) {
        self.init(id: id, name: name, arguments: .object(args.mapValues { .string($0) }))
    }

    /// 字符串参数(数字也转文本)。
    public func string(_ key: String) -> String? { arguments[key]?.stringValue }

    /// 数字参数(字符串里的数字也认)。
    public func number(_ key: String) -> Double? { arguments[key]?.doubleValue }

    /// 布尔参数(字符串 "true" / "false" 也认)。
    public func bool(_ key: String) -> Bool? {
        switch arguments[key] {
        case .bool(let value): return value
        case .string(let value):
            switch value.lowercased() {
            case "true": return true
            case "false": return false
            default: return nil
            }
        default: return nil
        }
    }

    /// 面板展示用:参数值按键序拼接。
    public var argumentSummary: String {
        guard case .object(let object) = arguments else { return "" }
        return object.sorted { $0.key < $1.key }.compactMap { $0.value.stringValue }.joined(separator: " ")
    }
}

/// 工具执行结果(detail 纯文本,回喂大脑 + 面板展示)。
public struct ToolResult: Sendable, Equatable, Codable {
    public let ok: Bool
    public let detail: String
    /// 工具看过的截图(look;JPEG)。只进会话记录(ADR-0020),不回喂模型
    public let image: Data?
    /// 动作效果分档(票 A-1):动过手的动作路径必填;只读工具(list_apps/look)与
    /// 参数校验失败(没有投递语义)为 nil。A-1 纯结构重构:ok 与 detail 的既有语义不变。
    public let effect: ActionEffect?
    /// 给用户看的一张卡(ADR-0069),可选:只进会话记录与消息列表,不回喂模型
    public let card: ToolCard?

    public init(ok: Bool, detail: String, image: Data? = nil, effect: ActionEffect? = nil, card: ToolCard? = nil) {
        self.ok = ok
        self.detail = detail
        self.image = image
        self.effect = effect
        self.card = card
    }

    /// 效果版构造(票 A-1 起动作路径用它):ok 由效果派生——
    /// rejected、refused = 失败;confirmed/delivered/uncertain 视为成功
    /// (uncertain 照旧报成功:「已触发,看下一轮观察」,免得模型误重试)。
    /// 个别既有路径 ok 语义不同(如打字 all_channels_failed 报失败)的,
    /// 用完整 init 显式传 ok。
    public init(effect: ActionEffect, detail: String, image: Data? = nil) {
        self.init(ok: effect != .rejected && effect != .refused, detail: detail, image: image, effect: effect)
    }

    public static func success(_ detail: String, card: ToolCard? = nil) -> ToolResult { ToolResult(ok: true, detail: detail, card: card) }
    public static func failure(_ detail: String) -> ToolResult { ToolResult(ok: false, detail: detail) }
}

extension ToolResult {
    private enum CodingKeys: String, CodingKey { case ok, detail, image, effect, card }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // effect 是 A-1 新增键:旧会话日志里没有,缺省 nil
        ok = try container.decode(Bool.self, forKey: .ok)
        detail = try container.decode(String.self, forKey: .detail)
        image = try container.decodeIfPresent(Data.self, forKey: .image)
        effect = try container.decodeIfPresent(ActionEffect.self, forKey: .effect)
        card = try container.decodeIfPresent(ToolCard.self, forKey: .card)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ok, forKey: .ok)
        try container.encode(detail, forKey: .detail)
        try container.encodeIfPresent(image, forKey: .image)
        try container.encodeIfPresent(effect, forKey: .effect)
        try container.encodeIfPresent(card, forKey: .card)
    }
}

extension ToolResult: CustomStringConvertible {
    public var description: String { "ToolResult(\(ok ? "ok" : "fail"): \(detail))" }
}

// MARK: - 执行器

/// 工具执行器(注册表、门控中间件等都实现它;装饰器可层层套)。
public protocol ToolExecuting: Sendable {
    /// 本执行器可用的工具目录(原样喂给模型)
    var specs: [ToolSpec] { get }
    /// 执行一次调用。工具自身的失败用 `.failure` 表达;只有「中止整个任务」才抛错
    /// (CancellationError、GateDenied)。
    func execute(_ call: ToolCall) async throws -> ToolResult
    /// 一次运行开工前让工具就绪:工具目录要到运行前才定得下来的(如 MCP:按需拉起 server、取工具清单,ADR-0018)在这里做。
    /// 编排层在拍目录快照、建执行器链之前调。必须是协议的正式要求:调用方拿的是 `any ToolExecuting`,
    /// 只写在扩展里不会动态派发,各执行器自己的实现就永远不会被调到
    func prepare() async
    /// 问用户之前就能定下来做不成的(要发的事件发不出、参数不对):回原因,不弹放行卡。nil = 照常走门控。
    /// 与 `prepare` 一样得是协议的正式要求;包着别的执行器的要往里传
    func refusalBeforeGate(_ call: ToolCall) async -> ToolResult?
}

extension ToolExecuting {
    /// 默认什么都不做:内建工具的目录是现成的
    public func prepare() async {}
    public func refusalBeforeGate(_: ToolCall) async -> ToolResult? { nil }
}

extension ToolResult {
    /// 话先到、放行卡没挂出来(让路)时回喂给模型的结果。空转识别按它认,不算「连着被拦」;对话窗口认出它,换成说给用户的话
    public static let approvalWithdrawn = ToolResult(effect: .refused, detail: """
    未执行:等放行时用户说了新的话,这个动作没有执行。
    先看他说了什么;还要做就重新调用,会再问一次
    """)

    /// 同一句规矩给问卡(ADR-0063):话先到、问卡没挂出来
    public static let questionWithdrawn = ToolResult(effect: .refused, detail: """
    未执行:要问用户时用户说了新的话,这个问题没有问出来。
    先看他说了什么;还要问就重新调用
    """)

    /// 同一步里有调用让了路之后,排在后面、还没执行的调用回的话
    public static let afterWithdrawal = ToolResult(effect: .refused, detail: "未执行:刚收到用户新的话,这一条没有执行;先看过再决定")

    /// 是不是让路的那个结果(放行卡或问卡)。效果也要对:执行过的调用(如 MCP 报错原文)可能碰巧是同一段话
    public var isWithdrawn: Bool {
        effect == .refused && (detail == Self.approvalWithdrawn.detail || detail == Self.questionWithdrawn.detail)
    }
}
