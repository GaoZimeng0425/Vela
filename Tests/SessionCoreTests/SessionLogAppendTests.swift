import Foundation
import Testing
@testable import SessionCore

// 追加的基础规矩:给号、记时刻、快照返回、校验拒绝。
// 对照 DSH core/session/src/index.ts 的 Session.append。

@Suite("追加与校验", .timeLimit(.minutes(1)))
struct SessionLogAppendTests {
    @Test("seq 连续且等于日志长度;time 单调不减")
    func seqContiguousAndTimeMonotonic() throws {
        let log = try SessionLog(id: "s")
        var previousTime: Int64 = 0
        for index in 0..<5 {
            let event = try appendUser(log, text: "第\(index)条")
            #expect(event.seq.value == index)
            #expect(log.seq.value == index + 1)
            #expect(event.time >= previousTime)
            previousTime = event.time
        }
    }

    @Test("append 返回的是入日志的那条事件")
    func appendReturnsLoggedEvent() throws {
        let log = try SessionLog(id: "s")
        let event = try appendUser(log, text: "你好")
        let at = try #require(log.eventAt(seq: event.seq))
        #expect(at == event)
        #expect(at.data == .userMessage(makeUser("你好")))
        #expect(at.surfaceOp == .append)
    }

    @Test("载荷是值语义:入日志后改调用侧的值,日志不受影响")
    func payloadIsSnapshot() throws {
        let log = try SessionLog(id: "s")
        var message = makeUser("改前")
        let event = try log.append(.userMessage(message), surfaceOp: .append)
        message.content = [ContentBlock.text(TextBlock(text: "改后"))]
        let logged = try #require(log.eventAt(seq: event.seq))
        #expect(logged.data == .userMessage(makeUser("改前")))
    }

    @Test("非有限的 Double 被拒:温度 NaN、JSONValue 里的无穷都进不了日志")
    func nonFiniteNumbersRejected() throws {
        let log = try SessionLog(id: "s")
        var config = LlmCallConfig(provider: "p", model: "m")
        config.temperature = Double.nan
        #expect(throws: SessionError.self) {
            try log.append(.requestHeader(RequestHeaderData(header: EpochHeader(config: config), reason: .initial)))
        }
        #expect(throws: SessionError.self) {
            try log.append(.toolResult(ToolResultData(
                turn: 0, step: 0, message: makeToolResult("c1", "结果"),
                meta: .object(["ratio": .number(Double.infinity)]))),
                surfaceOp: .append)
        }
        // 拒绝之后日志长度不变。
        #expect(log.seq.value == 0)
    }

    @Test("不认识的类型进不了日志:开放口子的事件一律 ignorable=true;类型名非空、带命名空间、不撞已知类型")
    func pluginRecordsForcedIgnorable() throws {
        let log = try SessionLog(id: "s")
        let event = try log.append(.plugin(PluginRecord(type: "vela/gate/decided", data: .object(["ok": .bool(true)]))))
        #expect(event.ignorable == true)
        #expect(event.type == "vela/gate/decided")
        #expect(throws: SessionError.self) {
            try log.append(.plugin(PluginRecord(type: "", data: .null)))
        }
        // 与本构建认识的类型同名:写进文件再读回来会按那个类型解载荷,当场拒。
        #expect(throws: SessionError.self) {
            try log.append(.plugin(PluginRecord(type: "turn/start", data: .object(["turn": .number(0)]))))
        }
        // 不是 `<命名空间>/<名字>` 的形状。
        for type in ["gate", "/gate", "vela/"] {
            #expect(throws: SessionError.self) {
                try log.append(.plugin(PluginRecord(type: type, data: .null)))
            }
        }
        // 拒绝之后日志里只有第一条。
        #expect(log.seq.value == 1)
    }

    @Test("tool/result 的 error 只许在 isError 时出现")
    func toolResultErrorRequiresIsError() throws {
        let log = try SessionLog(id: "s")
        try appendTurnStart(log, turn: 0)
        // isError 为 true:合法。
        try log.append(.toolResult(ToolResultData(
            turn: 0, step: 0,
            message: makeToolResult("c1", "失败", isError: true),
            error: ToolResultError(name: "E", code: "X"))),
            surfaceOp: .append)
        // isError 缺省:拒绝。
        #expect(throws: SessionError.self) {
            try log.append(.toolResult(ToolResultData(
                turn: 0, step: 0,
                message: makeToolResult("c2", "结果"),
                error: ToolResultError(name: "E", code: "X"))),
                surfaceOp: .append)
        }
    }

    @Test("developer/message 的 headerSeq 与工具新增必须同有同无;引用的头必须能唯一命中工具")
    func developerHeaderRules() throws {
        let log = try SessionLog(id: "s")
        try appendTurnStart(log, turn: 0)
        let headerEvent = try appendHeader(log, tools: [makeToolSchema("search")])

        // 有新增、没 headerSeq:拒。
        #expect(throws: SessionError.self) {
            try log.append(.developerMessage(DeveloperMessageData(
                turn: 0, step: 0,
                message: DeveloperMessage(id: "d1", content: [ContentBlock.toolAddition(ToolAdditionBlock(toolName: "search"))], source: .user))),
                surfaceOp: .append)
        }
        // 没新增、带 headerSeq:拒。
        #expect(throws: SessionError.self) {
            try log.append(.developerMessage(DeveloperMessageData(
                turn: 0, step: 0,
                message: DeveloperMessage(id: "d2", content: [ContentBlock.text(TextBlock(text: "指令"))], source: .user),
                headerSeq: headerEvent.seq)),
                surfaceOp: .append)
        }
        // headerSeq 指向未来:拒。
        #expect(throws: SessionError.self) {
            try log.append(.developerMessage(DeveloperMessageData(
                turn: 0, step: 0,
                message: DeveloperMessage(id: "d3", content: [ContentBlock.toolAddition(ToolAdditionBlock(toolName: "search"))], source: .user),
                headerSeq: try SessionSeq(log.seq.value + 3))),
                surfaceOp: .append)
        }
        // headerSeq 指向的头里没有这个工具:拒。
        #expect(throws: SessionError.self) {
            try log.append(.developerMessage(DeveloperMessageData(
                turn: 0, step: 0,
                message: DeveloperMessage(id: "d4", content: [ContentBlock.toolAddition(ToolAdditionBlock(toolName: "missing"))], source: .user),
                headerSeq: headerEvent.seq)),
                surfaceOp: .append)
        }
        // 引用参数不是 JSON 对象的工具:拒。
        let broken = ToolSchema(name: "broken", description: "参数不是对象", parameters: .string("no"))
        let brokenHeader = try log.append(.requestHeader(RequestHeaderData(
            header: EpochHeader(config: LlmCallConfig(provider: "p", model: "m"), tools: [broken]),
            reason: .change)))
        #expect(throws: SessionError.self) {
            try log.append(.developerMessage(DeveloperMessageData(
                turn: 0, step: 0,
                message: DeveloperMessage(id: "d5", content: [ContentBlock.toolAddition(ToolAdditionBlock(toolName: "broken"))], source: .user),
                headerSeq: brokenHeader.seq)),
                surfaceOp: .append)
        }
        // 合法路径:唯一命中,通过。
        try log.append(.developerMessage(DeveloperMessageData(
            turn: 0, step: 0,
            message: DeveloperMessage(id: "d6", content: [
                ContentBlock.toolAddition(ToolAdditionBlock(toolName: "search")),
                ContentBlock.toolRemoval(ToolRemovalBlock(toolName: "search")),
            ], source: .user),
            headerSeq: headerEvent.seq)),
            surfaceOp: .append)
    }

    @Test("非 developer 消息不许带工具增删块;工具名不能为空")
    func toolChangeBlocksRequireDeveloperRole() throws {
        let log = try SessionLog(id: "s")
        try appendTurnStart(log, turn: 0)
        #expect(throws: SessionError.self) {
            try log.append(.userMessage(UserMessage(
                id: "u1",
                content: [ContentBlock.toolRemoval(ToolRemovalBlock(toolName: "search"))],
                source: .user)),
                surfaceOp: .append)
        }
        #expect(throws: SessionError.self) {
            try log.append(.developerMessage(DeveloperMessageData(
                turn: 0, step: 0,
                message: DeveloperMessage(id: "d1", content: [ContentBlock.toolAddition(ToolAdditionBlock(toolName: ""))], source: .user))),
                surfaceOp: .append)
        }
    }

    @Test("request/header 的规范形状:空 tools 与空 adapterDefaults 必须省略")
    func requestHeaderCanonical() throws {
        let log = try SessionLog(id: "s")
        try appendTurnStart(log, turn: 0)
        #expect(throws: SessionError.self) {
            try log.append(.requestHeader(RequestHeaderData(
                header: EpochHeader(config: LlmCallConfig(provider: "p", model: "m"), tools: []),
                reason: .initial)))
        }
        #expect(throws: SessionError.self) {
            try log.append(.requestHeader(RequestHeaderData(
                header: EpochHeader(config: LlmCallConfig(provider: "p", model: "m"), adapterDefaults: LlmCallConfigAdapterDefaults()),
                reason: .initial)))
        }
    }

    @Test("消息形状:空 id、不匹配的 toolCallId、空的模型来源都在追加现场被拒")
    func messageShapeCheckedAtAppend() throws {
        let log = try SessionLog(id: "s")
        try appendTurnStart(log, turn: 0)
        // 空 id。
        #expect(throws: SessionError.self) {
            try log.append(.userMessage(UserMessage(id: "", content: [], source: .user)), surfaceOp: .append)
        }
        // toolCallId 与 source.callId 不一致(TS 靠类型保证一致;Swift 值域在运行时查)。
        #expect(throws: SessionError.self) {
            try log.append(.toolResult(ToolResultData(
                turn: 0, step: 0,
                message: ToolResultMessage(id: "t", content: [], source: ToolMessageSource(callId: "c1"), toolCallId: "其他"))),
                surfaceOp: .append)
        }
        // 助手消息缺 provider/model。
        #expect(throws: SessionError.self) {
            try log.append(.assistantMessage(AssistantMessageData(
                turn: 0, step: 0,
                message: AssistantMessage(id: "a", content: [], source: ModelMessageSource(provider: "", model: "")),
                stream: [])),
                surfaceOp: .append)
        }
    }

    @Test("观察者在回调里读日志不挂起:读到含本事件的完整日志、surface 与派生历史")
    func observerCanReadLogInsideCallback() throws {
        let log = try SessionLog(id: "s")
        try appendTurnStart(log, turn: 0)
        let sawEvent = Box<SessionEvent?>()
        let sawSeq = Box<Int>()
        let sawNodes = Box<Int?>()
        let sawMessages = Box<Int?>()
        _ = log.addEventObserver { log, event in
            // 回调里读单条、surface 与派生历史:主锁可重入,同线程不挂起。
            sawEvent.set(log.eventAt(seq: event.seq))
            sawSeq.set(log.seq.value)
            sawNodes.set((try? log.surface())?.nodes.count)
            sawMessages.set((try? log.deriveMessages())?.count)
        }
        let event = try appendUser(log, text: "一条")
        #expect(sawEvent.current == event)
        #expect(sawSeq.current == 2)
        #expect(sawNodes.current == 1)
        #expect(sawMessages.current == 1)
    }

    @Test("会话头校验:版本、id、createdAt、cwd、委托深度")
    func headerValidation() throws {
        #expect(throws: SessionError.self) {
            try SessionLog(id: "s", header: SessionHeader(version: 99, id: "s", createdAt: 0))
        }
        #expect(throws: SessionError.self) {
            try SessionLog(id: "s", header: SessionHeader(id: "别的", createdAt: 0))
        }
        #expect(throws: SessionError.self) {
            try SessionLog(id: "s", header: SessionHeader(id: "s", createdAt: -1))
        }
        #expect(throws: SessionError.self) {
            try SessionLog(id: "s", header: SessionHeader(id: "s", createdAt: 0, cwd: "相对/路径"))
        }
        #expect(throws: SessionError.self) {
            try SessionLog(id: "s", header: SessionHeader(id: "s", createdAt: 0, delegationDepth: -1))
        }
        // 合法的最小头可以建。
        _ = try SessionLog(id: "s", header: SessionHeader(id: "s", createdAt: 0, cwd: "/tmp"))
    }

    @Test("SessionSeq 与 SessionLogOffset 拒绝负数;JSON 解码负 seq 报错")
    func seqValidation() throws {
        #expect(throws: SessionError.self) { try SessionSeq(-1) }
        #expect(throws: SessionError.self) { try SessionLogOffset(-2) }
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(SessionEvent.self, from: Data(#"{"type":"turn/start","seq":-1,"time":0,"data":{"turn":0}}"#.utf8))
        }
    }
}
