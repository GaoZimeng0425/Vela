import AgentCore
import Foundation
import SecretVault

/// 发给模型之前把密钥换成引用(ADR-0040 门 A)。套在模型客户端外面:用户的话、工具结果、MCP 返回、屏幕观察、
/// 记忆与摘要都要经这里出去,以后新加的来源也不用各接一次。截图不管——图里看得见的密钥换不了。
struct MaskingModel: LanguageModel {
    let inner: any LanguageModel
    let masker: SecretMasker

    /// 请求里有引用时接在尾部的说明。放尾部不放系统提示词:那里一变,整段前缀缓存都要重来
    static let note = """
    形如 ⟦secret:N⟧ 的是用户密钥的引用,你看不到真值。要用就把整个引用原样写进工具参数,执行时会换成真值;\
    命令写得复杂(反引号、heredoc、单独的脚本文件)换不了时,改读环境变量 VELA_SECRET_N(同一条命令里提到这个名字就会给)。\
    不要猜它的内容,也不要让用户再发一遍。
    """

    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await event in inner.stream(await masker.mask(request)) { continuation.yield(event) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

extension SecretMasker {
    /// 一次请求里的全部文字。工具声明不动:名字与参数表不是自由文本
    func mask(_ request: ModelRequest) async -> ModelRequest {
        await settled { await self.maskOnce(request) }
    }

    /// 后面的文字里才认出来的密钥,前面可能已经原样放过去了:换到没有新发现为止,至多三遍
    func settled<Value: Sendable>(_ pass: @Sendable () async -> Value) async -> Value {
        for _ in 0..<2 {
            let before = discoveries
            let result = await pass()
            if discoveries == before { return result }
        }
        return await pass()
    }

    private func maskOnce(_ request: ModelRequest) async -> ModelRequest {
        let system = await mask(request.system)
        var items: [ConversationItem] = []
        for item in request.items { items.append(await mask(item)) }
        var context: String?
        if let original = request.runtimeContext { context = await mask(original) }
        if ([system, context ?? ""] + items.map(\.searchableText)).contains(where: { $0.contains(SecretRef.openingMark) }) {
            context = [context, MaskingModel.note].compactMap(\.self).joined(separator: "\n")
        }
        return ModelRequest(system: system, items: items, tools: request.tools, runtimeContext: context, controls: request.controls,
                            sessionID: request.sessionID)
    }

    private func mask(_ item: ConversationItem) async -> ConversationItem {
        switch item {
        case .user(let text):
            return .user(await mask(text))
        case .userWithImages(let text, let images):
            // 图里看得见的密钥换不了,与截图一样原样带过去
            return .userWithImages(await mask(text), images)
        case .observation(let observation):
            return .observation(await mask(observation))
        case .assistant(let message):
            var calls: [ToolCall] = []
            for call in message.calls {
                calls.append(ToolCall(id: call.id, name: call.name, arguments: await mask(call.arguments)))
            }
            var reasoning: String?
            if let original = message.reasoning { reasoning = await mask(original) }
            return .assistant(AssistantMessage(text: await mask(message.text), calls: calls, reasoning: reasoning))
        case .toolResult(let callID, let name, let result):
            return .toolResult(callID: callID, name: name, result: await mask(result))
        }
    }

    func mask(_ observation: Observation) async -> Observation {
        Observation(text: await mask(observation.text), imageJPEG: observation.imageJPEG, capturedAt: observation.capturedAt)
    }

    func mask(_ result: ToolResult) async -> ToolResult {
        ToolResult(ok: result.ok, detail: await mask(result.detail), image: result.image, effect: result.effect)
    }

    private func mask(_ value: JSONValue) async -> JSONValue {
        switch value {
        case .string(let text):
            return .string(await mask(text))
        case .array(let values):
            var masked: [JSONValue] = []
            for value in values { masked.append(await mask(value)) }
            return .array(masked)
        case .object(let fields):
            var masked: [String: JSONValue] = [:]
            for (key, value) in fields { masked[key] = await mask(value) }
            return .object(masked)
        case .null, .bool, .number:
            return value
        }
    }
}

private extension ConversationItem {
    /// 找「有没有引用」用的文字
    var searchableText: String {
        switch self {
        case .user(let text), .userWithImages(let text, _): text
        case .observation(let observation): observation.text
        case .assistant(let message): message.text + message.calls.flatMap { $0.arguments.strings }.joined(separator: "\n")
        case .toolResult(_, _, let result): result.detail
        }
    }
}

extension JSONValue {
    /// 里面的全部字符串,键名也算
    var strings: [String] {
        switch self {
        case .string(let text): [text]
        case .array(let values): values.flatMap(\.strings)
        case .object(let fields): fields.keys + fields.values.flatMap(\.strings)
        case .null, .bool, .number: []
        }
    }

    /// 每个字符串(键名也算)过一遍 `transform`,结构不变
    func mappingStrings(_ transform: (String) -> String) -> JSONValue {
        switch self {
        case .string(let text): .string(transform(text))
        case .array(let values): .array(values.map { $0.mappingStrings(transform) })
        case .object(let fields): .object(Dictionary(fields.map { (transform($0), $1.mappingStrings(transform)) }, uniquingKeysWith: { _, last in last }))
        case .null, .bool, .number: self
        }
    }
}
