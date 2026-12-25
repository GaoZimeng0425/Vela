import Foundation

// 外部挂钩的线格式,接 `HookWire.swift`:事件载荷的 JSON(输入)、各点的结论怎么从 JSON 翻译回来(返回)、按事件名挂的表

// MARK: - 输入:事件载荷

extension RunDidStart {
    public var hookInput: JSONValue {
        var fields: [String: JSONValue] = [:]
        HookWire.put("stepLimit", stepLimit.map { .number(Double($0)) }, into: &fields)
        return .object(fields)
    }
}

extension InputDidArrive {
    public var hookInput: JSONValue {
        var fields: [String: JSONValue] = ["text": .string(text), "seq": .number(Double(seq)), "opening": .bool(opening)]
        HookWire.put("id", id.map(JSONValue.string), into: &fields)
        return .object(fields)
    }
}

extension StepBoundary {
    public var hookInput: JSONValue {
        var fields: [String: JSONValue] = ["step": .number(Double(step)), "hasSteer": .bool(hasSteer), "last": .bool(last)]
        HookWire.put("stepLimit", stepLimit.map { .number(Double($0)) }, into: &fields)
        // 这一步是第一步时没有 previous;上一步没有调用时是空数组
        HookWire.put("previous", previous.map { .array($0.map(callOutcome)) }, into: &fields)
        return .object(fields)
    }
}

extension CompactionWillRun {
    public var hookInput: JSONValue {
        var inside: [String: JSONValue] = ["system": .string(envelope.system), "tools": .array(envelope.tools.map(HookWire.json)),
                                           "observes": .bool(envelope.observes)]
        HookWire.put("runtimeContext", envelope.runtimeContext.map(JSONValue.string), into: &inside)
        HookWire.put("runFirstSeq", envelope.runFirstSeq.map { .number(Double($0)) }, into: &inside)
        return .object(["step": .number(Double(step)), "envelope": .object(inside)])
    }
}

extension ObservationWillRecord {
    public var hookInput: JSONValue {
        .object(["step": .number(Double(step)), "observation": observationJSON(observation)])
    }
}

extension RequestWillSend {
    public var hookInput: JSONValue {
        var inside: [String: JSONValue] = ["system": .string(request.system), "items": .array(request.items.map(item)),
                                           "tools": .array(request.tools.map(HookWire.json))]
        HookWire.put("runtimeContext", request.runtimeContext.map(JSONValue.string), into: &inside)
        return .object(["step": .number(Double(step)), "request": .object(inside), "controls": HookWire.json(controls)])
    }
}

extension RequestDidFail {
    public var hookInput: JSONValue {
        .object(["step": .number(Double(step)), "attempt": .number(Double(attempt)),
                 "error": .object(["message": .string(String(describing: error))])])
    }
}

extension ReplyWillRecord {
    public var hookInput: JSONValue {
        .object(["step": .number(Double(step)), "reply": replyJSON(reply), "wrapUp": .bool(wrapUp)])
    }
}

extension PlanCalls {
    public var hookInput: JSONValue {
        .object(["step": .number(Double(step)), "calls": .array(calls.map(HookWire.json)),
                 "declarations": .array(declarations.map { .object(["needsFreshObservation": .bool($0.needsFreshObservation),
                                                                    "runsConcurrently": .bool($0.runsConcurrently)]) })])
    }
}

extension CallWillExecute {
    public var hookInput: JSONValue {
        .object(["step": .number(Double(step)), "index": .number(Double(index)), "call": HookWire.json(call)])
    }
}

extension ResultWillRecord {
    public var hookInput: JSONValue {
        .object(["step": .number(Double(step)), "call": HookWire.json(call), "result": HookWire.json(result)])
    }
}

extension TurnWillEnd {
    public var hookInput: JSONValue {
        .object(["reason": .string(reasonName), "step": .number(Double(step))])
    }

    private var reasonName: String {
        switch reason {
        case .modelDone: return "modelDone"
        case .stepLimit: return "stepLimit"
        case .stuck: return "stuck"
        case .hook: return "hook"
        case .truncated: return "truncated"
        }
    }
}

extension TurnDidEnd {
    public var hookInput: JSONValue { .object(["outcome": outcomeJSON(outcome)]) }
}

extension RunDidEnd {
    public var hookInput: JSONValue {
        var fields: [String: JSONValue] = [:]
        HookWire.put("outcome", outcome.map(outcomeJSON), into: &fields)
        HookWire.put("failure", failure.map { .object(["reason": .string($0.reason), "error": .string(String(describing: $0.error))]) },
                     into: &fields)
        return .object(fields)
    }
}

extension Thinking {
    public var hookInput: JSONValue { .object(["step": .number(Double(step))]) }
}

extension TextDelta {
    public var hookInput: JSONValue { .object(["text": .string(text)]) }
}

extension Executing {
    public var hookInput: JSONValue { .object(["step": .number(Double(step)), "call": HookWire.json(call)]) }
}

extension ToolFinished {
    public var hookInput: JSONValue { .object(["call": HookWire.json(call), "result": HookWire.json(result)]) }
}

// MARK: - 返回:结论

extension AddedEntries {
    /// `added`:紧跟这条话追加的话(字符串数组;单独一个字符串也算一项)
    init?(hookJSON value: JSONValue) {
        guard let fields = HookWire.fields(value), let listed = fields["added"], let texts = HookWire.texts(listed) else { return nil }
        self.init(texts)
    }
}

extension TailAddition {
    /// `perStep`、`steady`:各是字符串数组;一样都没给取不到
    init?(hookJSON value: JSONValue) {
        guard let fields = HookWire.fields(value) else { return nil }
        var perStep: [String] = []
        var steady: [String] = []
        if let listed = fields["perStep"] {
            guard let texts = HookWire.texts(listed) else { return nil }
            perStep = texts
        }
        if let listed = fields["steady"] {
            guard let texts = HookWire.texts(listed) else { return nil }
            steady = texts
        }
        guard !(perStep.isEmpty && steady.isEmpty) else { return nil }
        self.init(perStep: perStep, steady: steady)
    }
}

extension StepDecision {
    /// `ending`(stuck、reason)收口、`added`、`tail`;几样可以同时给,一样都没给取不到。
    /// 写了 stuck: true 的按「连着被拦」算(原地打转是哪一路信号只有内建的空转识别知道)
    init?(hookJSON value: JSONValue) {
        guard let fields = HookWire.fields(value) else { return nil }
        var ending: TurnEnding?
        var added: AddedEntries?
        var tail: TailAddition?
        if let listed = fields["ending"] {
            guard let inner = HookWire.fields(listed), let given = inner["reason"], let reason = HookWire.string(given),
                  !reason.isEmpty else { return nil }
            var stuck = false
            if let flag = inner["stuck"] {
                guard let parsed = HookWire.bool(flag) else { return nil }
                stuck = parsed
            }
            ending = TurnEnding(stuck: stuck, reason: reason)
        }
        if let listed = fields["added"] {
            guard let entries = AddedEntries(hookJSON: .object(["added": listed])) else { return nil }
            added = entries
        }
        if let listed = fields["tail"] {
            guard let addition = TailAddition(hookJSON: listed) else { return nil }
            tail = addition
        }
        guard ending != nil || added != nil || tail != nil else { return nil }
        self.init(ending: ending, added: added ?? .noOpinion, tail: tail ?? .noOpinion)
    }
}

extension CompactionDecision {
    /// `skip`:这次不压
    init?(hookJSON value: JSONValue) {
        guard let fields = HookWire.fields(value), let given = fields["skip"], let skip = HookWire.bool(given) else { return nil }
        self = skip ? .skipCompaction : .noOpinion
    }
}

extension ObservationEdit {
    /// `observation`:换成的那份观察(text 必给;image 是 base64 的 JPEG,没给就是没有图)
    init?(hookJSON value: JSONValue) {
        guard let fields = HookWire.fields(value), let listed = fields["observation"], let inner = HookWire.fields(listed),
              let given = inner["text"], let text = HookWire.string(given) else { return nil }
        var image: Data?
        if let given = inner["image"] {
            guard let data = HookWire.data(given) else { return nil }
            image = data
        }
        self.init(Observation(text: text, imageJPEG: image))
    }
}

extension RequestControls {
    /// `controls`:maxOutputTokens、thinking、thinkingEffort;没写的项不动。小数、非正数的上限取不到
    init?(hookJSON value: JSONValue) {
        guard let fields = HookWire.fields(value), let listed = fields["controls"], let inner = HookWire.fields(listed) else { return nil }
        var controls = RequestControls()
        if let given = inner["maxOutputTokens"] {
            guard let tokens = HookWire.int(given), tokens > 0 else { return nil }
            controls.maxOutputTokens = tokens
        }
        if let given = inner["thinking"] {
            guard let thinking = HookWire.bool(given) else { return nil }
            controls.thinking = thinking
        }
        if let given = inner["thinkingEffort"] {
            guard let effort = HookWire.string(given) else { return nil }
            controls.thinkingEffort = effort
        }
        guard !controls.isEmpty else { return nil }
        self = controls
    }
}

extension RetryDecision {
    /// 等待秒数的上限:再长多半是写错了(大到越界的值换算成毫秒时会崩),当翻译不成
    private static let maxSeconds: Double = 3600

    /// `retryAfterSeconds`:等这么久再整步重发(0 到 3600 秒);`giveUp`:明确不重试。两个都写以重试为准;一样都没给取不到
    init?(hookJSON value: JSONValue) {
        guard let fields = HookWire.fields(value) else { return nil }
        if let given = fields["retryAfterSeconds"] {
            guard case .number(let seconds) = given, seconds.isFinite, seconds >= 0, seconds <= Self.maxSeconds else { return nil }
            self = .retry(after: .milliseconds((seconds * 1000).rounded()))
            return
        }
        guard let given = fields["giveUp"], let giveUp = HookWire.bool(given) else { return nil }
        self = giveUp ? .giveUp : .noOpinion
    }
}

extension ReplyEdit {
    /// `keepCalls`:留下的调用在原回复里的序号(从 0 起,先后不变);`text`:删过之后的文字。只许减:
    /// 留下的调用得是原回复里的一段、文字得是原文删出来的,减得不对取不到
    init?(hookJSON value: JSONValue, keeping original: AssistantMessage) {
        guard let fields = HookWire.fields(value) else { return nil }
        var text: String?
        var kept: [ToolCall]?
        if let given = fields["text"] {
            guard let edited = HookWire.string(given) else { return nil }
            text = edited
        }
        if let given = fields["keepCalls"] {
            guard case .array(let listed) = given else { return nil }
            var calls: [ToolCall] = []
            for item in listed {
                guard let index = HookWire.int(item), original.calls.indices.contains(index) else { return nil }
                calls.append(original.calls[index])
            }
            kept = calls
        }
        guard text != nil || kept != nil else { return nil }
        self.init(AssistantMessage(text: text ?? original.text, calls: kept ?? original.calls))
    }
}

extension CallPlan {
    /// `verdicts`:键是调用在回复里的序号,值是 run、runTogether 或 {"skip": 回喂的话}。序号越界、别的写法取不到
    init?(hookJSON value: JSONValue, total: Int) {
        guard let fields = HookWire.fields(value), let listed = fields["verdicts"], let inner = HookWire.fields(listed) else { return nil }
        var verdicts: [Int: CallVerdict] = [:]
        for (key, given) in inner {
            guard let index = Int(key), (0..<total).contains(index) else { return nil }
            if let name = HookWire.string(given) {
                switch name {
                case "run": verdicts[index] = .run
                case "runTogether": verdicts[index] = .runTogether
                default: return nil
                }
            } else if let skip = HookWire.fields(given), let detail = skip["skip"].flatMap(HookWire.string) {
                verdicts[index] = .skip(ToolResult(effect: .refused, detail: detail))
            } else {
                return nil
            }
        }
        guard !verdicts.isEmpty else { return nil }
        self.init(of: total, verdicts: verdicts)
    }
}

extension CallBlock {
    /// `block`:拦下,回喂给模型的话
    init?(hookJSON value: JSONValue) {
        guard let fields = HookWire.fields(value), let given = fields["block"], let detail = HookWire.string(given) else { return nil }
        self = .block(detail: detail)
    }
}

extension ResultEdit {
    /// `detail`:改写后的回喂文字;`image`:base64 的 JPEG。一样都没给取不到
    init?(hookJSON value: JSONValue) {
        guard let fields = HookWire.fields(value) else { return nil }
        var detail: String?
        var image: Data?
        if let given = fields["detail"] {
            guard let text = HookWire.string(given) else { return nil }
            detail = text
        }
        if let given = fields["image"] {
            guard let data = HookWire.data(given) else { return nil }
            image = data
        }
        guard detail != nil || image != nil else { return nil }
        self.init(detail: detail, image: image)
    }
}

extension TurnEndDecision {
    /// `again`:再发一次请求,尾部加的话(perStep、steady);`added`:追加的话。没有 again 时只追加
    init?(hookJSON value: JSONValue) {
        guard let fields = HookWire.fields(value) else { return nil }
        var again: TailAddition?
        var added: AddedEntries?
        if let listed = fields["again"] {
            guard let tail = TailAddition(hookJSON: listed) else { return nil }
            again = tail
        }
        if let listed = fields["added"] {
            guard let entries = AddedEntries(hookJSON: .object(["added": listed])) else { return nil }
            added = entries
        }
        guard let again else {
            guard let added else { return nil }
            self = .adding(added)
            return
        }
        self = .onceMore(tail: again, added: added ?? .noOpinion)
    }
}

// MARK: - 挂

extension LoopEvents {
    /// 按事件的名字挂一个外部挂钩(ADR-0028 第 5 节「名字 → 事件的表」)。注册的先后照旧决定收到的先后:
    /// 在内建挂钩都注册完之后调,外部挂钩就排在内建之后——给结论的点上,内建已经给了定论的它不再问;
    /// 改写类的点上,它看到的是内建改过的。事件名认不到抛 `HookWireError`
    @discardableResult
    public func on(_ hook: String, event name: String, caller: LoopExternalCaller) throws -> LoopEvents.Handle {
        guard let mount = HookWireMounts.byName[name] else { throw HookWireError(event: name) }
        return mount(self, hook, caller)
    }
}

/// 名字 → 事件:每行把事件实例上的类型化注册,包成按名字的一次调用
private enum HookWireMounts {
    typealias Mount = @Sendable (LoopEvents, String, LoopExternalCaller) -> LoopEvents.Handle

    static let byName: [String: Mount] = [
        RunDidStart.name: { events, hook, caller in
            events.on(hook) { (event: RunDidStart) in try await HookWire.notify(caller, input: event.hookInput) }
        },
        InputDidArrive.name: { events, hook, caller in
            events.on(hook) { (event: InputDidArrive) -> AddedEntries in
                try await HookWire.reply(caller, event: InputDidArrive.name, input: event.hookInput,
                                         decode: { AddedEntries(hookJSON: $0) })
            }
        },
        StepBoundary.name: { events, hook, caller in
            events.on(hook) { (event: StepBoundary) -> StepDecision in
                try await HookWire.reply(caller, event: StepBoundary.name, input: event.hookInput,
                                         decode: { StepDecision(hookJSON: $0) })
            }
        },
        CompactionWillRun.name: { events, hook, caller in
            events.on(hook) { (event: CompactionWillRun) -> CompactionDecision in
                try await HookWire.reply(caller, event: CompactionWillRun.name, input: event.hookInput,
                                         decode: { CompactionDecision(hookJSON: $0) })
            }
        },
        ObservationWillRecord.name: { events, hook, caller in
            events.on(hook) { (event: ObservationWillRecord) -> ObservationEdit in
                try await HookWire.reply(caller, event: ObservationWillRecord.name, input: event.hookInput,
                                         decode: { ObservationEdit(hookJSON: $0) })
            }
        },
        RequestWillSend.name: { events, hook, caller in
            events.on(hook) { (event: RequestWillSend) -> RequestControls in
                try await HookWire.reply(caller, event: RequestWillSend.name, input: event.hookInput,
                                         decode: { RequestControls(hookJSON: $0) })
            }
        },
        RequestDidFail.name: { events, hook, caller in
            events.on(hook) { (event: RequestDidFail) -> RetryDecision in
                try await HookWire.reply(caller, event: RequestDidFail.name, input: event.hookInput,
                                         decode: { RetryDecision(hookJSON: $0) })
            }
        },
        ReplyWillRecord.name: { events, hook, caller in
            events.on(hook) { (event: ReplyWillRecord) -> ReplyEdit in
                try await HookWire.reply(caller, event: ReplyWillRecord.name, input: event.hookInput, decode: { value in
                    // 只许减:减得不对的当翻译不成,不让整轮出错
                    guard let edit = ReplyEdit(hookJSON: value, keeping: event.reply) else { return nil }
                    return edit.validates(against: event.reply) ? edit : nil
                })
            }
        },
        PlanCalls.name: { events, hook, caller in
            events.on(hook) { (event: PlanCalls) -> CallPlan in
                try await HookWire.reply(caller, event: PlanCalls.name, input: event.hookInput,
                                         decode: { CallPlan(hookJSON: $0, total: event.calls.count) })
            }
        },
        CallWillExecute.name: { events, hook, caller in
            events.on(hook) { (event: CallWillExecute) -> CallBlock in
                try await HookWire.reply(caller, event: CallWillExecute.name, input: event.hookInput,
                                         decode: { CallBlock(hookJSON: $0) })
            }
        },
        ResultWillRecord.name: { events, hook, caller in
            events.on(hook) { (event: ResultWillRecord) -> ResultEdit in
                try await HookWire.reply(caller, event: ResultWillRecord.name, input: event.hookInput,
                                         decode: { ResultEdit(hookJSON: $0) })
            }
        },
        TurnWillEnd.name: { events, hook, caller in
            events.on(hook) { (event: TurnWillEnd) -> TurnEndDecision in
                try await HookWire.reply(caller, event: TurnWillEnd.name, input: event.hookInput,
                                         decode: { TurnEndDecision(hookJSON: $0) })
            }
        },
        TurnDidEnd.name: { events, hook, caller in
            events.on(hook) { (event: TurnDidEnd) in try await HookWire.notify(caller, input: event.hookInput) }
        },
        RunDidEnd.name: { events, hook, caller in
            events.on(hook) { (event: RunDidEnd) in try await HookWire.notify(caller, input: event.hookInput) }
        },
        Thinking.name: { events, hook, caller in
            events.on(hook) { (event: Thinking) in try await HookWire.notify(caller, input: event.hookInput) }
        },
        TextDelta.name: { events, hook, caller in
            events.on(hook) { (event: TextDelta) in try await HookWire.notify(caller, input: event.hookInput) }
        },
        Executing.name: { events, hook, caller in
            events.on(hook) { (event: Executing) in try await HookWire.notify(caller, input: event.hookInput) }
        },
        ToolFinished.name: { events, hook, caller in
            events.on(hook) { (event: ToolFinished) in try await HookWire.notify(caller, input: event.hookInput) }
        },
    ]
}

// MARK: - 载荷里的几个值

private func callOutcome(_ outcome: CallOutcome) -> JSONValue {
    .object(["call": HookWire.json(outcome.call), "result": HookWire.json(outcome.result), "delivered": .bool(outcome.delivered)])
}

private func observationJSON(_ observation: Observation) -> JSONValue {
    var fields: [String: JSONValue] = ["text": .string(observation.text), "capturedAt": .number(observation.capturedAt)]
    HookWire.put("image", observation.imageJPEG.map { .string($0.base64EncodedString()) }, into: &fields)
    return .object(fields)
}

private func replyJSON(_ reply: AssistantMessage) -> JSONValue {
    var fields: [String: JSONValue] = ["text": .string(reply.text), "calls": .array(reply.calls.map(HookWire.json))]
    HookWire.put("reasoning", reply.reasoning.map(JSONValue.string), into: &fields)
    return .object(fields)
}

private func item(_ item: ConversationItem) -> JSONValue {
    switch item {
    case .user(let text):
        return .object(["role": .string("user"), "text": .string(text)])
    case .userWithImages(let text, let images):
        // 只给张数:base64 塞进钩子载荷又大又没用
        return .object(["role": .string("user"), "text": .string(text), "images": .number(Double(images.count))])
    case .observation(let observation):
        var fields = HookWire.fields(observationJSON(observation)) ?? [:]
        fields["role"] = .string("observation")
        return .object(fields)
    case .assistant(let reply):
        var fields = HookWire.fields(replyJSON(reply)) ?? [:]
        fields["role"] = .string("assistant")
        return .object(fields)
    case .toolResult(let callID, let name, let result):
        return .object(["role": .string("toolResult"), "callID": .string(callID), "name": .string(name),
                        "result": HookWire.json(result)])
    }
}

private func outcomeJSON(_ outcome: LoopOutcome) -> JSONValue {
    var fields: [String: JSONValue] = [
        "finalText": .string(outcome.finalText), "lastToolOK": .bool(outcome.lastToolOK),
        "hitStepLimit": .bool(outcome.hitStepLimit), "stuck": .bool(outcome.stuck),
        "truncated": .bool(outcome.truncated), "droppedCalls": .number(Double(outcome.droppedCalls)),
        "turn": .number(Double(outcome.turn)), "lastStep": .number(Double(outcome.lastStep)),
    ]
    HookWire.put("ending", outcome.boundaryEnding.map { ending in
        .object(["stuck": .bool(ending.stuck), "reason": .string(ending.reason), "cause": .string(ending.cause.rawValue)])
    }, into: &fields)
    HookWire.put("stuckReason", outcome.stuckReason.map { .string($0.rawValue) }, into: &fields)
    HookWire.put("usage", outcome.usage.map(HookWire.json), into: &fields)
    return .object(fields)
}
