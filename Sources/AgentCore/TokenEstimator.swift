import Foundation

/// 记账:按字符估算下一次请求的 token(ADR-0024 4.8 第 3 条)。
/// 算的是模型投影 + 系统提示词 + 工具定义 + 状态块,外加为下一步新观察预留的余量;每步现算,不缓存(只是一遍字符计数)。
/// 估法:ASCII 每 `asciiCharsPerToken`(默认 3)个码点算 1 个——英文散文实际约 4 个一 token、代码与 JSON 约 3 个,
/// 取后者,大致不偏;非 ASCII(中文等)每个码点算 1 个——中文实际约 1.3–1.6 字一 token,只有这部分偏保守。
/// 接口回报的真实用量按 ADR-0026 第 3 节校准:`calibratedRequestTokens` 以账上最近的用量为锚点现算缩放系数,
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
    /// 说明锚点那次的估算与用量差得离谱(一条异常用量、观察的截图被剥离等),钳到端点,免得把估算带偏
    public static let calibrationScaleLimits = 0.25...4.0

    /// 锚定后的下一次请求估算:账上有可用的用量锚点时 = 系数 ×(`nextRequestTokens` 的纯估算),没有时就是纯估算。
    /// 系数每次现算(`calibrationScale`),不另存状态
    public func calibratedRequestTokens(_ ledger: Conversation, envelope: RequestEnvelope) -> Int {
        let plain = nextRequestTokens(ledger, envelope: envelope)
        guard let scale = calibrationScale(ledger, envelope: envelope) else { return plain }
        return max(0, Int((Double(plain) * scale).rounded()))
    }

    /// 缩放系数 = 锚点那次请求的估算量 ÷ 接口回报的真实输入(含命中缓存的部分,与估算同口径)。
    /// 锚点是账上最近一条「带用量、带请求戳」的模型回复;不可用返回 nil——没有这样的回复(旧账、没回报)、
    /// 它引用的请求配置或发出的条目已不在账上、请求头对不上(见下)、或两边的数算不出来。
    ///
    /// 请求头三样按 ADR-0026 第 3 节「锚点只在模型与工具清单没变时才用」核对:system 与 tools 直接和这次要发的
    /// 请求(`envelope`)比;当前请求的模型名到不了压缩器(它随循环住在组装根),用账上最近一条请求配置的模型代替——
    /// 换模型后第一次发请求就会因配置变了重记一条,之后这条检查就对不上、回到纯估算。唯一漏网的窗口是换模型后
    /// 还没发过请求的那次压缩检查,那时 system / tools 若也未变,会多校准一次,错一回估算,可接受
    public func calibrationScale(_ ledger: Conversation, envelope: RequestEnvelope) -> Double? {
        let anchor = ledger.entries.reversed().lazy.filter { $0.usage != nil && $0.requestStamp != nil }
            .compactMap { entry -> LedgerEntry? in
                guard case .assistant = entry.item else { return nil }
                return entry
            }.first
        guard let anchor, let usage = anchor.usage, let stamp = anchor.requestStamp else { return nil }
        guard let configEntry = ledger.entry(at: stamp.requestSeq), case .request(let config) = configEntry.kind else { return nil }
        guard envelope.system == config.system, envelope.tools == config.tools else { return nil }
        if let latest = ledger.latestRequest, latest.config.model != config.model { return nil }
        // 那次请求的估算量原样算出来:头部按它引用的请求配置(系统提示词、工具定义、尾部),条目按请求戳里的清单逐条取
        // (原条目入账后不变,替换只是另加条目盖住它)。观察的截图字节若已剥离(重启拼回的账没有图),
        // 估出来偏小、系数偏大,由钳制兜住
        var sent = 0
        for seq in stamp.sentSeqs {
            guard let item = ledger.entry(at: seq)?.item else { return nil }
            sent += tokens(of: item)
        }
        let head = tokens(of: RequestEnvelope(system: config.system, tools: config.tools,
                                              runtimeContext: config.requestTail(runtimeContext: stamp.runtimeContext)))
        guard usage.input > 0, head + sent > 0 else { return nil }
        let scale = Double(usage.input) / Double(head + sent)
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
