import Foundation
@testable import SessionCore

// 测试公共的构造助手:照 DSH 一轮里的顺序拼一条最小日志
// (turn/start → request/header → system/message → user/message → step/start →
//  assistant/message → tool/call → tool/result → step/end → turn/end)。

func makeUser(_ text: String, id: String = "u1") -> UserMessage {
    UserMessage(id: id, content: [ContentBlock.text(TextBlock(text: text))], source: .user)
}

func makeSystem(_ text: String, id: String = "s1") -> SystemMessage {
    SystemMessage(id: id,
                  content: text.isEmpty ? [] : [ContentBlock.text(TextBlock(text: text))],
                  source: SystemPromptMessageSource())
}

func makeAssistant(_ text: String, calls: [ToolCallBlock] = [], id: String = "a1") -> AssistantMessage {
    var content: [ContentBlock] = text.isEmpty ? [] : [ContentBlock.text(TextBlock(text: text))]
    content.append(contentsOf: calls.map { ContentBlock.toolCall($0) })
    return AssistantMessage(id: id, content: content, source: ModelMessageSource(provider: "p", model: "m"))
}

func makeToolResult(_ callId: String, _ text: String, isError: Bool = false, id: String = "t1") -> ToolResultMessage {
    ToolResultMessage(id: id,
                      content: [ContentBlock.text(TextBlock(text: text))],
                      source: ToolMessageSource(callId: callId),
                      toolCallId: callId,
                      isError: isError ? true : nil)
}

func makeToolSchema(_ name: String) -> ToolSchema {
    ToolSchema(name: name, description: "工具 \(name)", parameters: .object(["type": .string("object")]))
}

func makeHeader(tools: [ToolSchema]? = nil) -> EpochHeader {
    EpochHeader(config: LlmCallConfig(provider: "p", model: "m"), tools: tools)
}

@discardableResult
func appendTurnStart(_ log: SessionLog, turn: Int) throws -> SessionEvent {
    try log.append(.turnStart(TurnStartData(turn: turn)))
}

@discardableResult
func appendTurnEnd(_ log: SessionLog, turn: Int, reason: TurnEndReason = .completed) throws -> SessionEvent {
    try log.append(.turnEnd(TurnEndData(turn: turn, reason: reason)))
}

@discardableResult
func appendStepStart(_ log: SessionLog, turn: Int, step: Int) throws -> SessionEvent {
    try log.append(.stepStart(StepStartData(turn: turn, step: step)))
}

@discardableResult
func appendStepEnd(_ log: SessionLog, turn: Int, step: Int) throws -> SessionEvent {
    try log.append(.stepEnd(StepEndData(turn: turn, step: step)))
}

@discardableResult
func appendHeader(_ log: SessionLog, tools: [ToolSchema]? = nil, reason: RequestHeaderReason = .initial) throws -> SessionEvent {
    try log.append(.requestHeader(RequestHeaderData(header: makeHeader(tools: tools), reason: reason)))
}

@discardableResult
func appendSystem(_ log: SessionLog, turn: Int, step: Int, text: String) throws -> SessionEvent {
    try log.append(.systemMessage(SystemMessageData(turn: turn, step: step, message: makeSystem(text))),
                   surfaceOp: .append)
}

@discardableResult
func appendUser(_ log: SessionLog, text: String) throws -> SessionEvent {
    try log.append(.userMessage(makeUser(text)), surfaceOp: .append)
}

@discardableResult
func appendAssistant(_ log: SessionLog, turn: Int, step: Int, text: String, calls: [ToolCallBlock] = []) throws -> SessionEvent {
    try log.append(.assistantMessage(AssistantMessageData(
        turn: turn, step: step, message: makeAssistant(text, calls: calls), stream: [])),
        surfaceOp: .append)
}

@discardableResult
func appendToolCall(_ log: SessionLog, turn: Int, step: Int, callId: String, name: String = "read") throws -> SessionEvent {
    try log.append(.toolCall(ToolCallData(turn: turn, step: step, callId: callId, name: name, arguments: "{}")))
}

@discardableResult
func appendToolResult(_ log: SessionLog, turn: Int, step: Int, callId: String, text: String = "ok") throws -> SessionEvent {
    try log.append(.toolResult(ToolResultData(turn: turn, step: step, message: makeToolResult(callId, text))),
                   surfaceOp: .append)
}

/// 一条完整的轮:系统提示词 + 用户消息 + 一步(带一次工具调用与结果)。
/// 10 条事件:turn/start、request/header、system/message、user/message、step/start、
/// assistant/message、tool/call、tool/result、step/end、turn/end。
func appendOneTurn(_ log: SessionLog, turn: Int, userText: String = "你好") throws {
    try appendTurnStart(log, turn: turn)
    try appendHeader(log)
    try appendSystem(log, turn: turn, step: 0, text: "系统提示词")
    try appendUser(log, text: userText)
    try appendStepStart(log, turn: turn, step: 0)
    try appendAssistant(log, turn: turn, step: 0, text: "回复")
    try appendToolCall(log, turn: turn, step: 0, callId: "c\(turn)")
    try appendToolResult(log, turn: turn, step: 0, callId: "c\(turn)")
    try appendStepEnd(log, turn: turn, step: 0)
    try appendTurnEnd(log, turn: turn)
}

/// 线程安全的记录板,供观察者顺序断言用。
final class Trail: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func note(_ name: String) { lock.withLock { items.append(name) } }
    var all: [String] { lock.withLock { items } }
}

/// 单格盒子:回调里把读到的东西带出来,给断言用。
final class Box<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?
    func set(_ value: T) { lock.withLock { stored = value } }
    var current: T? { lock.withLock { stored } }
}
