import Foundation

/// 记账:按字符估算下一次请求的 token(ADR-0024 4.8 第 3 条)。
/// 算的是模型投影 + 系统提示词 + 工具定义 + 状态块,外加为下一步新观察预留的余量;每步现算,不缓存(只是一遍字符计数)。
/// 估法:ASCII 每 `asciiCharsPerToken`(默认 3)个码点算 1 个——英文散文实际约 4 个一 token、代码与 JSON 约 3 个,
/// 取后者,大致不偏;非 ASCII(中文等)每个码点算 1 个——中文实际约 1.3–1.6 字一 token,只有这部分偏保守。
/// 拿到接口实际用量后再校准(换这几个系数即可;现在模型接口还不回报用量)。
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

    /// 下一次请求的估算:账以外的部分 + 模型投影(与 `AgentLoop` 发出的同一份)里除观察以外的条目 + 新观察的余量。
    ///
    /// 观察单独算:压缩检查在步边界、新观察还没入账,而观察规则只留最新一条,下一次请求带的是马上要采的那条,
    /// 不是视图里现有的那条。所以把视图里的观察换成一份余量:文本按账上最近一次观察的长度,
    /// 截图不论最近一次带没带都按 `imageTokens` 留(传感器下一步可能带图,宁可早触发)。
    /// 账上还没有观察时只留截图那份。强制压缩时(新观察已入账)同样以它为准,不重复计。
    /// 不观察的运行(`RequestEnvelope.observes` 为 false,如主 Agent)不留余量:估算 = 账以外的部分 + 视图。
    public func nextRequestTokens(_ ledger: Conversation, envelope: RequestEnvelope) -> Int {
        let withoutObservations = ledger.compactedForModel(keepingLatestObservations: 0)
        let reserve = envelope.observes ? observationReserve(ledger) : 0
        return withoutObservations.reduce(tokens(of: envelope) + reserve) { $0 + tokens(of: $1) }
    }

    /// 新观察的余量:最近一次观察的文本 + 一张截图 + 结构开销。
    func observationReserve(_ ledger: Conversation) -> Int {
        let latest = ledger.entries.reversed().lazy.compactMap { entry -> Observation? in
            guard case .item(.observation(let observation), _) = entry.kind else { return nil }
            return observation
        }.first
        return tokens(of: latest?.text ?? "") + imageTokens + messageOverheadTokens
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
        case .observation(let observation):
            body = tokens(of: observation.text) + (observation.imageJPEG == nil ? 0 : imageTokens)
        case .assistant(let message):
            body = message.calls.reduce(tokens(of: message.text)) {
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
