import Foundation
import SessionCore

/// 记账:按字符估算下一次请求的 token(ADR-0024 4.8 第 3 条)。
/// 算的是给模型的历史(事件日志沿 surface 折出的那份)+ 系统提示词 + 工具定义 + 状态块,外加为下一步新观察预留的余量;
/// 每步现算,不缓存(只是一遍字符计数)。
/// 估法:ASCII 每 `asciiCharsPerToken`(默认 3)个码点算 1 个——英文散文实际约 4 个一 token、代码与 JSON 约 3 个,
/// 取后者,大致不偏;非 ASCII(中文等)每个码点算 1 个——中文实际约 1.3–1.6 字一 token,只有这部分偏保守。
/// 接口回报的真实用量按 ADR-0026 第 3 节校准:`calibratedRequestTokens` 以日志里最近的用量为锚点现算缩放系数,
/// 压缩检查用校准后的数(见 `ToolResultSlimming`);`nextRequestTokens` 仍是纯估算,是系数的另一头。
public struct TokenEstimator: Sendable, Equatable {
    /// ASCII 码点几个算一个 token
    public let asciiCharsPerToken: Int
    /// 一张截图算多少 token
    public let imageTokens: Int
    /// 每条消息(及每个工具定义)的结构开销:角色、分隔、调用 id 等
    public let messageOverheadTokens: Int

    public init(asciiCharsPerToken: Int = 3, imageTokens: Int = 2_000, messageOverheadTokens: Int = 4) {
        self.asciiCharsPerToken = max(1, asciiCharsPerToken)
        self.imageTokens = max(0, imageTokens)
        self.messageOverheadTokens = max(0, messageOverheadTokens)
    }

    /// 下一次请求的估算:历史以外的部分(系统提示词、工具定义、请求尾部)+ 给模型的历史(`SessionHistory`,与 `AgentLoop` 发出的同一份)里
    /// 除观察以外的条目 + 新观察的余量。
    ///
    /// 观察单独算:压缩检查在步边界、新观察还没入账,而历史里只带最新一条,下一次请求带的是马上要采的那条,
    /// 不是历史里现有的那条。所以把历史里的观察换成一份余量:文本按最近一次观察的长度,
    /// 截图不论最近一次带没带都按 `imageTokens` 留(传感器下一步可能带图,宁可早触发)。
    /// 还没有观察时只留截图那份。强制压缩时(新观察已入账)同样以它为准,不重复计。
    /// 这一步不观察(`RequestEnvelope.observes` 为 false,如没动屏幕的主 Agent 轮)不留余量,也不会有新观察来顶替:
    /// 估算 = 历史以外的部分 + 历史(本轮里已有的观察照计)。
    public func nextRequestTokens(_ history: SessionHistory, envelope: RequestEnvelope) -> Int {
        let reserve = envelope.observes ? observationReserve(history) : 0
        return history.items.reduce(tokens(of: envelope) + reserve) {
            $0 + (envelope.observes && $1.isObservation ? 0 : tokens(of: $1))
        }
    }

    /// 新观察的余量:最近一次观察的文本 + 一张截图 + 结构开销。
    func observationReserve(_ history: SessionHistory) -> Int {
        tokens(of: history.latestObservation?.text ?? "") + imageTokens + messageOverheadTokens
    }

    public func tokens(of envelope: RequestEnvelope) -> Int {
        let head = tokens(of: envelope.system) + messageOverheadTokens
        let tail = envelope.runtimeContext.map { tokens(of: $0) + messageOverheadTokens } ?? 0
        return envelope.tools.reduce(head + tail) { sum, spec in
            let params = spec.parameters.reduce(0) { $0 + tokens(of: $1.type) + tokens(of: $1.name) + tokens(of: $1.description) }
            return sum + tokens(of: spec.name) + tokens(of: spec.description) + params + messageOverheadTokens
        }
    }

    /// 一条会话条目按发给模型的内容估(工具结果连带效果标签,见 `ActionEffect.modelTag`)。
    public func tokens(of item: ConversationItem) -> Int {
        let body: Int
        switch item {
        case .user(let text):
            body = tokens(of: text)
        case .userWithImages(let text, let images):
            // 按张数算,不看字节:瘦身与校准那两条路都不取图
            body = tokens(of: text) + images.count * imageTokens
        case .observation(let observation):
            body = tokens(of: observation.text) + (observation.imageJPEG == nil ? 0 : imageTokens)
        case .assistant(let message):
            // 思考也发回模型(ADR-0026 第 5 节),一并算进去
            body = message.calls.reduce(tokens(of: message.text) + tokens(of: message.reasoning ?? "")) {
                $0 + tokens(of: $1.id) + tokens(of: $1.name) + tokens(of: $1.arguments.encoded()) + messageOverheadTokens
            }
        case .toolResult(let callID, let name, let result):
            body = tokens(of: callID) + tokens(of: name) + tokens(of: result.detail) + tokens(of: result.effect?.modelTag ?? "")
        }
        return body + messageOverheadTokens
    }

    public func tokens(of text: String) -> Int {
        var ascii = 0, other = 0
        for scalar in text.unicodeScalars {
            if scalar.isASCII { ascii += 1 } else { other += 1 }
        }
        return other + (ascii + asciiCharsPerToken - 1) / asciiCharsPerToken
    }

    // MARK: - 估算锚定(ADR-0026 第 3 节)

    /// 锚定系数的钳制区间(实施定的;ADR-0026 第 3 节「限在一个合理区间」):真系数落在区间外,
    /// 说明锚点那次的估算与用量差得离谱(一条异常用量、观察的图取不回等),钳到端点,免得把估算带偏
    public static let calibrationScaleLimits = 0.25...4.0

    /// 锚定后的下一次请求估算:日志里有可用的用量锚点时 = 系数 ×(`nextRequestTokens` 的纯估算),没有时就是纯估算。
    /// 系数每次现算(`calibrationScale`),不另存状态
    public func calibratedRequestTokens(_ session: SessionLog, history: SessionHistory, envelope: RequestEnvelope) throws -> Int {
        let plain = nextRequestTokens(history, envelope: envelope)
        guard let scale = try calibrationScale(session, envelope: envelope) else { return plain }
        return max(0, Int((Double(plain) * scale).rounded()))
    }

    /// 缩放系数 = 接口回报的真实输入(含命中缓存的部分,与估算同口径)÷ 锚点那次请求的估算量。
    /// 锚点是日志里最近一条带用量的模型回复;不可用返回 nil——没有这样的回复(旧记录、没回报)、
    /// 它当时的请求头或尾部复原不出来、请求头对不上(见下)、或两边的数算不出来。
    ///
    /// 请求头三样按 ADR-0026 第 3 节「锚点只在模型与工具清单没变时才用」核对:system 与 tools 直接和这次要发的
    /// 请求(`envelope`)比,工具清单按日志里的形状比(两边同一个编码);模型用日志里最近一条请求头的模型代替——
    /// 换模型后第一次发请求就会因配置变了重记一条,之后这条检查就对不上、回到纯估算。
    public func calibrationScale(_ session: SessionLog, envelope: RequestEnvelope) throws -> Double? {
        let events = session.snapshotEvents()
        // 锚点:最近一条带用量的回复,连同它之前生效的请求头与请求尾部。
        guard let replySeq = events.lastIndex(where: {
            if case .assistantMessage(let data) = $0.data { return data.usage != nil }
            return false
        }) else { return nil }
        guard case .assistantMessage(let reply) = events[replySeq].data, let usage = reply.usage else { return nil }
        var header: EpochHeader?
        var tail: String?
        for event in events[..<replySeq] {
            switch event.data {
            case .requestHeader(let data): header = data.header
            case .plugin(let record) where record.type == VelaRecordType.requestTail.rawValue:
                if case .object(let fields) = record.data { tail = fields["runtimeContext"]?.stringValue }
            default: break
            }
        }
        guard let header else { return nil }
        // 那次发出去的系统提示词是面上开头那条;之后追加的更新算在条目里
        let system = try SessionRequestAssembly.systemPrompt(before: try SessionSeq(replySeq), in: session, events: events)
        guard envelope.system == system,
              SessionRequestAssembly.leading(header.tools)
              == SessionRequestAssembly.leading(envelope.tools.map(SessionRequestAssembly.schema(of:))) else { return nil }
        if let latest = events.last(where: { if case .requestHeader = $0.data { return true }; return false }),
           case .requestHeader(let data) = latest.data, data.header.config.model != header.config.model { return nil }
        // 那次请求的估算量原样算出来:头部按它之前的请求头(系统提示词、工具定义)与尾部;条目按那次请求发出时的
        // surface 逐条取(之后的压缩、瘦身、观察替换只是另加事件盖住它们,`items(before:)` 把被盖的放回来)。
        let sent = try SessionRequestAssembly.items(before: try SessionSeq(replySeq), in: session, events: events)
            .reduce(0) { $0 + tokens(of: $1) }
        let tools = (header.tools ?? []).map(SessionRequestAssembly.spec(of:))
        let head = tokens(of: RequestEnvelope(system: system ?? "", tools: tools, runtimeContext: tail))
        guard usage.inputTokens > 0, head + sent > 0 else { return nil }
        let scale = Double(usage.inputTokens) / Double(head + sent)
        guard scale.isFinite else { return nil }
        return min(max(scale, Self.calibrationScaleLimits.lowerBound), Self.calibrationScaleLimits.upperBound)
    }
}

/// 压缩的触发线(ADR-0024 4.8 第 3 条):估算达到模型窗口的 `triggerRatio`(默认 80%)就触发。
public struct ContextBudget: Sendable, Equatable {
    /// 模型窗口(token)
    public let windowTokens: Int
    /// 触发比例,取值 (0, 1]
    public let triggerRatio: Double

    public init(windowTokens: Int, triggerRatio: Double = 0.8) {
        self.windowTokens = max(1, windowTokens)
        self.triggerRatio = triggerRatio > 0 && triggerRatio <= 1 ? triggerRatio : 0.8
    }

    /// 触发线(token):达到即触发
    public var triggerTokens: Int { Int(Double(windowTokens) * triggerRatio) }

    public func reachesTrigger(_ tokens: Int) -> Bool { tokens >= triggerTokens }
}
