import Foundation

// 落盘抹密钥(ADR-0033 第 12 节):只在持久化边界把自由文本过一遍抹除器,内存里的事件不动,
// 没有像密钥的文本逐字不变(抹除器是恒等)。两个边界、一份决定:
// - JSONL 行:事件载荷是强类型,逐字段挑(`SessionEventData.redactingFreeText`);
// - 投影缓存文档:行值是折好的状态的 JSONValue,按键名挑(`SessionStateRedaction`)。
// 结构字段(id、时间、名字、数值、来源与不透明的适配器数据)两个边界都不碰;自有记录只挑
// `pluginTextKeys` 点名的类型与键,类型名与 AgentCore 的 `VelaRecordType` 逐字对应
// (本模块在它下面,引不到那个枚举)。

/// 内容块与流式记录里自由文本的挑选(五种消息共用)
enum SessionRedaction {
    /// text / reasoning 的正文与工具调用的参数原文是自由文本;图片、文件、工具增删与不认识的块没有自由文本,原样
    static func redacted(_ blocks: [ContentBlock], _ transform: (String) -> String) -> [ContentBlock] {
        blocks.map { block in
            switch block {
            case .text(let block): return .text(TextBlock(text: transform(block.text)))
            case .reasoning(let block): return .reasoning(ReasoningBlock(text: transform(block.text)))
            case .toolCall(let block): return .toolCall(ToolCallBlock(id: block.id, name: block.name, arguments: transform(block.arguments)))
            case .image, .file, .toolAddition, .toolRemoval, .unknown:
                return block
            }
        }
    }

    /// 打包的文本/调用参数增量与消息正文是同一份模型输出,一并抹(opaque 的适配器流块不动)
    static func redacted(_ records: [AssistantStreamRecord], _ transform: (String) -> String) -> [AssistantStreamRecord] {
        records.map { record in
            switch record {
            case .textChunks(let run): return .textChunks(run.redactingFreeText(transform))
            case .reasoningChunks(let run): return .reasoningChunks(run.redactingFreeText(transform))
            case .toolCallChunks(let run): return .toolCallChunks(run.redactingFreeText(transform))
            case .chunk: return record
            }
        }
    }
}

extension SessionEvent {
    /// 落盘前把自由文本字段过一遍抹除器:返回替换后的副本,原事件不动
    func redactingFreeText(_ transform: (String) -> String) -> SessionEvent {
        SessionEvent(seq: seq, time: time, data: data.redactingFreeText(transform),
                     ignorable: ignorable, surfaceOp: surfaceOp, sourceEventSeqs: sourceEventSeqs)
    }
}

extension SessionEventData {
    /// 只挑会进记录的自由文本:用户/模型/系统消息、工具结果与调用参数原文、流式增量、压缩摘要、
    /// 收件口里排着的话;观察文字、门控理由、听写终稿在自有记录的键名表里。其余事件没有自由文本,原样返回
    func redactingFreeText(_ transform: (String) -> String) -> SessionEventData {
        switch self {
        case .turnStart, .turnEnd, .stepStart, .stepEnd, .sessionEndSeed,
             .requestHeader, .requestContext, .compactionStart, .compactionEnd:
            return self
        case .userMessage(let message):
            return .userMessage(message.redactingFreeText(transform))
        case .developerMessage(let data):
            return .developerMessage(DeveloperMessageData(turn: data.turn, step: data.step,
                                                          message: data.message.redactingFreeText(transform),
                                                          headerSeq: data.headerSeq))
        case .systemMessage(let data):
            return .systemMessage(SystemMessageData(turn: data.turn, step: data.step,
                                                    message: data.message.redactingFreeText(transform)))
        case .assistantMessage(let data):
            return .assistantMessage(AssistantMessageData(turn: data.turn, step: data.step,
                                                          message: data.message.redactingFreeText(transform),
                                                          stream: SessionRedaction.redacted(data.stream, transform),
                                                          usage: data.usage, interrupted: data.interrupted))
        case .assistantAttempt(let data):
            return .assistantAttempt(AssistantAttemptData(turn: data.turn, step: data.step,
                                                          stream: SessionRedaction.redacted(data.stream, transform)))
        case .toolCall(let data):
            return .toolCall(ToolCallData(turn: data.turn, step: data.step, callId: data.callId, name: data.name,
                                          arguments: transform(data.arguments)))
        case .toolResult(let data):
            return .toolResult(ToolResultData(
                turn: data.turn, step: data.step,
                message: data.message.redactingFreeText(transform),
                error: data.error.map { ToolResultError(name: $0.name, code: $0.code, reason: $0.reason.map(transform)) },
                meta: data.meta))
        case .agentInboxSpliced(let splice):
            return .agentInboxSpliced(InboxSplice(target: splice.target, start: splice.start, removedCount: splice.removedCount,
                                                  inserted: splice.inserted.map { $0.redactingFreeText(transform) },
                                                  outcome: splice.outcome))
        case .compactionSummary(let data):
            return .compactionSummary(CompactionSummaryData(
                compactionId: data.compactionId, sourceCommandId: data.sourceCommandId,
                summary: SessionRedaction.redacted(data.summary, transform),
                shadowedRange: data.shadowedRange, shadowedSeqs: data.shadowedSeqs,
                shadowedTokenCount: data.shadowedTokenCount, provider: data.provider, model: data.model,
                maxTokens: data.maxTokens, usage: data.usage,
                rawOutput: data.rawOutput.map { SessionRedaction.redacted($0, transform) },
                llmStreamCall: data.llmStreamCall))
        case .plugin(let record):
            guard let keys = Self.pluginTextKeys[record.type] else { return self }
            return .plugin(PluginRecord(type: record.type,
                                        data: SessionStateRedaction.redactingJSONValue(record.data, keys: keys, transform)))
        }
    }

    /// 自有记录载荷里的自由文本键。键名表只覆盖有正文的记录:观察的文字(给模型看的那份是
    /// user/message,上面已抹)、门控的理由(里面有命令原文)、听写终稿;谱系、重试、请求尾部
    /// 等结构或机器文本不动
    private static let pluginTextKeys: [String: Set<String>] = [
        "vela/observation": ["text"],
        "vela/gate": ["reason"],
        "vela/utterance": ["text"],
    ]
}

extension UserMessage {
    func redactingFreeText(_ transform: (String) -> String) -> UserMessage {
        UserMessage(id: id, content: SessionRedaction.redacted(content, transform), source: source)
    }
}

extension DeveloperMessage {
    func redactingFreeText(_ transform: (String) -> String) -> DeveloperMessage {
        DeveloperMessage(id: id, content: SessionRedaction.redacted(content, transform), source: source)
    }
}

extension SystemMessage {
    func redactingFreeText(_ transform: (String) -> String) -> SystemMessage {
        SystemMessage(id: id, content: SessionRedaction.redacted(content, transform), source: source)
    }
}

extension AssistantMessage {
    func redactingFreeText(_ transform: (String) -> String) -> AssistantMessage {
        AssistantMessage(id: id, content: SessionRedaction.redacted(content, transform), source: source)
    }
}

extension ToolResultMessage {
    func redactingFreeText(_ transform: (String) -> String) -> ToolResultMessage {
        ToolResultMessage(id: id, content: SessionRedaction.redacted(content, transform), source: source,
                          toolCallId: toolCallId, isError: isError)
    }
}

extension AssistantTextChunkRun {
    func redactingFreeText(_ transform: (String) -> String) -> AssistantTextChunkRun {
        AssistantTextChunkRun(time0: time0, index: index, dt: dt, texts: texts.map(transform))
    }
}

extension AssistantToolCallChunkRun {
    func redactingFreeText(_ transform: (String) -> String) -> AssistantToolCallChunkRun {
        AssistantToolCallChunkRun(time0: time0, index: index, dt: dt, id: id, name: name, args: args.map(transform))
    }
}

/// 投影缓存行值(折好的状态的 JSONValue)的自由文本替换:收件口队列里的消息、聊天行的文本、
/// 任务步的一句话结果。键名表跨投影取并集——这些键在五份投影的状态里只挂在自由文本上
/// (「assistant」「notice」是 ChatFeed.Kind(Sources/Session)合成 Codable 的 case 键,
/// 「_0」是它无标签关联值的键;本模块在 Session 下面,类型引不到,键名写死在这里)。
enum SessionStateRedaction {
    static let freeTextKeys: Set<String> = ["text", "arguments", "summary", "note", "assistant", "notice", "_0"]

    static func redacting(_ value: JSONValue, _ transform: (String) -> String) -> JSONValue {
        redactingJSONValue(value, keys: freeTextKeys, transform)
    }

    /// 键名在 keys 里的字符串值过一遍抹除器;对象与数组照常递归,其余原样。
    /// 自有记录的载荷也走它(键由各记录类型自己的表给)
    static func redactingJSONValue(_ value: JSONValue, keys: Set<String>, _ transform: (String) -> String) -> JSONValue {
        switch value {
        case .object(let fields):
            var result: [String: JSONValue] = [:]
            result.reserveCapacity(fields.count)
            for (key, item) in fields {
                if keys.contains(key), case .string(let text) = item {
                    result[key] = .string(transform(text))
                } else {
                    result[key] = redactingJSONValue(item, keys: keys, transform)
                }
            }
            return .object(result)
        case .array(let items):
            return .array(items.map { redactingJSONValue($0, keys: keys, transform) })
        case .null, .bool, .string, .number:
            return value
        }
    }
}
