import Foundation

// 载荷级校验:对应 DSH core/session/src/surface.ts:155-220(validateSessionEventData)与
// core/session/src/validation.ts(assertMessageEventShape、assertSystemSectionMetadata、
// assertCurrentLlmShape)。每条校验的错误文本与 DSH 逐字对齐。
// TS 在编译期挡掉的形状错误(developer 角色配对、tool-addition 不许带内联 tool 等),
// Swift 靠强类型结构挡住,这里不再重复;字符串非空、id 配对这类值域错误 TS 也挡不住,
// 在 Swift 里改成这些函数的运行时校验,追加与种子/恢复两条路都跑。

/// surface 事件载荷里,模型可见消息的公共检查(五种产消息事件)。
/// // DSH core/session/src/validation.ts:289-339
public func assertMessageEventShape(_ event: SessionEvent, subject: String) throws {
    // 角色与事件的类型绑死、来源的种类与角色绑死(validation.ts:303-306、317-335):TS 里由字面量类型钉住;
    // Swift 的 role 与 kind 存的是普通字符串,解码进来的外来值要在这里复核——否则一条 user/message
    // 能带着 role:"assistant" 进日志,再经消息层编码时被悄悄改写。
    func requireRole(_ actual: String, _ expected: String) throws {
        if actual != expected {
            throw SessionError.invalidPayload("\(subject) message must have role \"\(expected)\"")
        }
    }
    func requireSourceKind(_ actual: String) throws {
        if actual.isEmpty {
            throw SessionError.invalidPayload("\(subject) message has invalid source")
        }
    }
    // 声明了形态就要带齐那种形态的字段(DSH `ContextFormed` 的合同,llm/src/message.ts:102-109):
    // snapshot 必带 sections、notice 必带 summary;其余形态与没声明的不带。
    func requireContextFormFields(_ source: MessageSource) throws {
        guard case .runtimeContext(let formed) = source else { return }
        let valid: Bool
        switch formed.form {
        case .snapshot?: valid = formed.sections != nil && formed.summary == nil
        case .notice?: valid = formed.summary != nil && formed.sections == nil
        default: valid = formed.sections == nil && formed.summary == nil
        }
        if !valid {
            throw SessionError.invalidPayload("\(subject) runtime-context source does not carry the fields its form requires")
        }
    }
    let message: SessionMessage
    switch event.data {
    case .userMessage(let m):
        try requireRole(m.role, "user")
        try requireSourceKind(m.source.kind)
        message = .user(m)
    case .developerMessage(let d):
        try requireRole(d.message.role, "developer")
        try requireSourceKind(d.message.source.kind)
        message = .developer(d.message)
    case .systemMessage(let d):
        try requireRole(d.message.role, "system")
        try requireSourceKind(d.message.source.kind)
        message = .system(d.message)
    case .assistantMessage(let d):
        try requireRole(d.message.role, "assistant")
        try requireSourceKind(d.message.source.kind)
        message = .assistant(d.message)
    case .toolResult(let d):
        try requireRole(d.message.role, "tool")
        try requireSourceKind(d.message.source.kind)
        message = .tool(d.message)
    default: return
    }
    // 图片块的 offloaded 是只写 true 的标记(DSH llm/llm/src/types.ts:497 `offloaded?: true`)。
    for block in message.content {
        if case .image(let image) = block, let offloaded = image.offloaded, !offloaded {
            throw SessionError.invalidPayload("\(subject) has an invalid offloaded image marker")
        }
    }
    if message.id.isEmpty {
        throw SessionError.invalidPayload("\(subject) lacks an identified message")
    }
    switch message {
    case .system(let m):
        if m.source.kind != "system-prompt" {
            throw SessionError.invalidPayload("\(subject) message must have system-prompt source")
        }
        try assertSystemSectionMetadata(m.source, content: m.content, subject: subject)
    case .assistant(let m):
        if m.source.kind != "model" || m.source.provider.isEmpty || m.source.model.isEmpty {
            throw SessionError.invalidPayload("\(subject) message must have model source")
        }
    case .tool(let m):
        if m.source.kind != "tool" || m.source.callId.isEmpty {
            throw SessionError.invalidPayload("\(subject) message must have tool source")
        }
        if m.toolCallId != m.source.callId {
            throw SessionError.invalidPayload("\(subject) message has mismatched tool call ids")
        }
    case .user(let m):
        try requireContextFormFields(m.source)
    case .developer(let m):
        try requireContextFormFields(m.source)
    }
}

/// system 来源的段归属校验:complete/reset 标记只许 true;有 reset 必须带 sections;
/// 带 sections 时内容必须全是文本块;段名唯一非空;active 段的 contentIndex 与 noticeIndex
/// 都要落在内容范围内且两两不重。
/// // DSH core/session/src/validation.ts:225-281
func assertSystemSectionMetadata(_ source: SystemPromptMessageSource, content: [ContentBlock], subject: String) throws {
    if let complete = source.complete, complete != true {
        throw SessionError.invalidPayload("\(subject) has invalid complete system prompt marker")
    }
    if let reset = source.reset, reset != true {
        throw SessionError.invalidPayload("\(subject) has invalid reset system prompt marker")
    }
    guard let sections = source.sections else {
        if source.reset != nil {
            throw SessionError.invalidPayload("\(subject) requires system section attribution")
        }
        return
    }
    // 带段归属时,内容必须全是文本块(指令或通知)。
    for block in content {
        guard case .text = block else {
            throw SessionError.invalidPayload("\(subject) has invalid system section attribution")
        }
    }
    var names = Set<String>()
    var indices = Set<Int>()
    for section in sections {
        if section.name.isEmpty || !names.insert(section.name).inserted {
            throw SessionError.invalidPayload("\(subject) has invalid system section attribution")
        }
        var references: [Int] = []
        switch section.state {
        case .active(let order, let contentIndex):
            references.append(contentIndex)
            _ = order
        case .retired:
            break
        }
        if let noticeIndex = section.noticeIndex {
            references.append(contentsOf: noticeIndex)
        }
        for index in references {
            if index < 0 || index >= content.count || !indices.insert(index).inserted {
                throw SessionError.invalidPayload("\(subject) has invalid system section attribution")
            }
        }
    }
}

/// 事件载荷级规矩。`subject` 是报错里的事件位置描述。
/// // DSH core/session/src/surface.ts:166-220
public func validateSessionEventData(_ event: SessionEvent, subject: String) throws {
    switch event.data {
    case .userMessage(let message):
        try rejectToolChangeBlocks(in: message.content, subject: subject)
    case .developerMessage(let data):
        var hasAdditions = false
        for block in data.message.content {
            switch block {
            case .toolAddition(let addition):
                if addition.toolName.isEmpty {
                    throw SessionError.invalidPayload("\(subject) tool-addition requires a nonempty toolName")
                }
                // tool-addition 不许带内联工具定义(surface.ts:191):ToolAdditionBlock 没有这个
                // 字段,类型已挡;此处只留出处。
                hasAdditions = true
            case .toolRemoval(let removal):
                if removal.toolName.isEmpty {
                    throw SessionError.invalidPayload("\(subject) tool-removal requires a nonempty toolName")
                }
            default:
                break
            }
        }
        // headerSeq 与工具新增必须同有同无。
        if hasAdditions ? (data.headerSeq == nil) : (data.headerSeq != nil) {
            throw SessionError.invalidPayload("\(subject) requires headerSeq exactly when tool additions are present")
        }
    case .systemMessage(let data):
        try rejectToolChangeBlocks(in: data.message.content, subject: subject)
    case .assistantMessage(let data):
        try rejectToolChangeBlocks(in: data.message.content, subject: subject)
    case .toolResult(let data):
        try rejectToolChangeBlocks(in: data.message.content, subject: subject)
    case .requestHeader(let data):
        if data.header.tools?.isEmpty == true {
            throw SessionError.invalidPayload("\(subject) must omit empty tools")
        }
        if let defaults = data.header.adapterDefaults, defaults.isEmpty {
            throw SessionError.invalidPayload("\(subject) must omit empty adapterDefaults")
        }
        // header.system 是退役字段(types.ts:268-271):EpochHeader 没有这个字段,类型已挡。
    default:
        break
    }
    // tool/result 的 error 只许在 isError 时出现(surface.ts:212-219)。
    if case .toolResult(let data) = event.data, data.error != nil, data.message.isError != true {
        throw SessionError.invalidPayload("\(subject) error requires message.isError === true")
    }
    // 只写 true 的标记:出现即必须为 true。TS 里这些字段的类型是字面量 `true`;Swift 存成 `Bool?`,
    // 调用方传 false 或解码进来 false 都要在运行时拒(DSH core/session/src/types.ts:368、414、447,
    // validation.ts:164-171)。不拒的后果不只形状:同一条事件追加时放行、做种子(分叉、恢复)时被拒,
    // 子会话的构造直接抛错。
    func requireTrueIfPresent(_ value: Bool?, _ marker: String) throws {
        if let value, !value {
            throw SessionError.invalidPayload("\(subject) has an invalid \(marker) marker")
        }
    }
    switch event.data {
    case .assistantMessage(let data):
        try requireTrueIfPresent(data.interrupted, "interrupted")
    case .sessionEndSeed(let data):
        try requireTrueIfPresent(data.inherited, "inherited")
    case .requestHeader(let data):
        try requireTrueIfPresent(data.startsSeries, "startsSeries")
        if let defaults = data.header.adapterDefaults {
            // 标记只有 true 一种取值;true 的标记必须对应配置里有这个字段。
            if let marker = defaults.reasoningEffort, marker != true || data.header.config.reasoningEffort == nil {
                throw SessionError.invalidPayload("\(subject) has invalid adapterDefaults")
            }
            if let marker = defaults.maxTokens, marker != true || data.header.config.maxTokens == nil {
                throw SessionError.invalidPayload("\(subject) has invalid adapterDefaults")
            }
        }
    case .compactionSummary(let data):
        try requireTrueIfPresent(data.llmStreamCall, "llmStreamCall")
        // 标了 llmStreamCall 的摘要必带完整的提供方输出(DSH compaction/compaction/src/types.ts:53-67 的和类型)。
        if data.llmStreamCall == true, data.rawOutput == nil {
            throw SessionError.invalidPayload("\(subject) marked llmStreamCall requires rawOutput")
        }
    default:
        break
    }
}

/// 非 developer 角色的消息不许带工具增删块(surface.ts:177-181)。
private func rejectToolChangeBlocks(in content: [ContentBlock], subject: String) throws {
    for block in content {
        if case .toolAddition = block { throw SessionError.invalidPayload("\(subject) tool-change blocks require developer role") }
        if case .toolRemoval = block { throw SessionError.invalidPayload("\(subject) tool-change blocks require developer role") }
    }
}

/// 种子/恢复边界的「当前 LLM 形状」校验:拒绝旧式请求头与畸形结算字段。
/// // DSH core/session/src/validation.ts:137-208
func assertCurrentLlmShape(_ event: SessionEvent, index: Int) throws {
    let subject = "seed \(event.type) at index \(index)"
    switch event.data {
    case .requestHeader(let data):
        if data.header.config.provider.isEmpty || data.header.config.model.isEmpty {
            throw SessionError.invalidPayload("\(subject) lacks provider/model")
        }
        if let effort = data.header.config.reasoningEffort, effort.isEmpty {
            throw SessionError.invalidPayload("\(subject) has an invalid reasoningEffort")
        }
        if let defaults = data.header.adapterDefaults {
            // 标记只有 true 一种取值;true 的标记必须对应配置里有这个字段。
            if let marker = defaults.reasoningEffort, marker != true || data.header.config.reasoningEffort == nil {
                throw SessionError.invalidPayload("\(subject) has invalid adapterDefaults")
            }
            if let marker = defaults.maxTokens, marker != true || data.header.config.maxTokens == nil {
                throw SessionError.invalidPayload("\(subject) has invalid adapterDefaults")
            }
        }
        if let startsSeries = data.startsSeries, startsSeries != true {
            throw SessionError.invalidPayload("\(subject) has an invalid startsSeries marker")
        }
    case .assistantAttempt(let data):
        try assertSettlementFields(turn: data.turn, step: data.step, subject: subject)
    case .assistantMessage(let data):
        try assertSettlementFields(turn: data.turn, step: data.step, subject: subject)
    default:
        break
    }
}

/// assistant 结算字段的值域:turn、step 非负(DSH assertAssistantSettlementShape)。
private func assertSettlementFields(turn: Int, step: Int, subject: String) throws {
    if turn < 0 || step < 0 {
        throw SessionError.invalidPayload("\(subject) has invalid settlement fields")
    }
}
