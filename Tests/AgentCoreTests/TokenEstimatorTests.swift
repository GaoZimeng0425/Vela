import Foundation
import Testing
@testable import AgentCore

/// 记账(ADR-0024 4.8 第 3 条):按字符估算模型投影 + 系统提示词 + 工具定义 + 状态块 + 新观察余量;触发线 80%。
@Suite("记账", .timeLimit(.minutes(1)))
struct TokenEstimatorTests {
    private let estimator = TokenEstimator(asciiCharsPerToken: 3, imageTokens: 100, messageOverheadTokens: 0)

    @Test("默认系数:ASCII 三个码点算一个,截图 2000,结构开销 4")
    func defaults() {
        let standard = TokenEstimator()
        #expect(standard.asciiCharsPerToken == 3)
        #expect(standard.imageTokens == 2_000)
        #expect(standard.messageOverheadTokens == 4)
    }

    @Test("ASCII 三个码点算一个(向上取整),其余每个码点算一个")
    func textEstimate() {
        #expect(estimator.tokens(of: "") == 0)
        #expect(estimator.tokens(of: "abc") == 1)
        #expect(estimator.tokens(of: "abcd") == 2)
        #expect(estimator.tokens(of: "中文") == 2)
        #expect(estimator.tokens(of: "ab中") == 2)
        #expect(estimator.tokens(of: "😀") == 1)  // 一个码点
    }

    @Test("条目按发给模型的内容估:截图另计、调用参数计入、工具结果连带效果标签")
    func itemEstimate() {
        #expect(estimator.tokens(of: .observation(Observation(text: "屏幕", imageJPEG: Data([1])))) == 102)
        #expect(estimator.tokens(of: .observation(Observation(text: "屏幕"))) == 2)
        let call = ToolCall(id: "c1", name: "open", arguments: .object(["app": .string("微信")]))
        #expect(estimator.tokens(of: .assistant(AssistantMessage(text: "好", calls: [call])))
                == 1 + estimator.tokens(of: "c1") + estimator.tokens(of: "open") + estimator.tokens(of: call.arguments.encoded()))
        let tagged = ToolResult(effect: .uncertain, detail: "已点")
        #expect(estimator.tokens(of: .toolResult(callID: "c1", name: "k", result: tagged))
                == 1 + 1 + 2 + estimator.tokens(of: ActionEffect.uncertain.modelTag!))
    }

    @Test("每条消息与每个工具定义加结构开销")
    func overhead() {
        let withOverhead = TokenEstimator(messageOverheadTokens: 4)
        #expect(withOverhead.tokens(of: .user("中")) == 5)
        let envelope = RequestEnvelope(system: "中", tools: [ToolSpec(name: "k", description: "", parameters: [])])
        #expect(withOverhead.tokens(of: envelope) == (1 + 4) + (1 + 4))
        let withContext = RequestEnvelope(system: "中", tools: envelope.tools, runtimeContext: "状态")
        #expect(withOverhead.tokens(of: withContext) == withOverhead.tokens(of: envelope) + 2 + 4)
    }

    @Test("请求估算 = 账以外的部分 + 模型投影里观察以外的条目(替换后的短版)+ 新观察余量")
    func requestEstimate() throws {
        let envelope = RequestEnvelope(
            system: "系统", tools: [ToolSpec(name: "look", description: "看", parameters: [ToolParam(type: "string", name: "q", description: "问")])],
            runtimeContext: "前台:备忘录")
        var ledger = Conversation(items: [.observation(Observation(text: "旧旧旧旧")), .user("一二三"), .observation(Observation(text: "新新"))])
        // 视图里那条观察不算,换成余量:最近一次观察的文本(2)+ 一张截图(100)
        #expect(estimator.observationReserve(ledger) == 2 + 100)
        #expect(estimator.nextRequestTokens(ledger, envelope: envelope) == estimator.tokens(of: envelope) + 3 + 102)
        try ledger.appendReplacement(.user("一"), covering: [2])
        #expect(estimator.nextRequestTokens(ledger, envelope: envelope) == estimator.tokens(of: envelope) + 1 + 102)
    }

    @Test("新观察余量:账上还没有观察时只留截图;最近一次观察被替换盖住也照样按它的文本留")
    func observationReserve() throws {
        #expect(estimator.observationReserve(Conversation(items: [.user("u")])) == 100)
        var ledger = Conversation(items: [.observation(Observation(text: "屏幕屏幕"))])
        try ledger.appendReplacement(.user("盖"), covering: [1])
        #expect(estimator.observationReserve(ledger) == 4 + 100)
        // 不重复计:视图里有几条观察,估算都只含一份余量
        let two = Conversation(items: [.observation(Observation(text: "甲")), .observation(Observation(text: "乙"))])
        #expect(estimator.nextRequestTokens(two, envelope: RequestEnvelope(system: "")) == 0 + 1 + 100)
    }

    @Test("不观察的运行(主 Agent):不留截图与观察余量,估算 = 账以外的部分 + 视图")
    func noObservationReserveWhenNotObserving() {
        let ledger = Conversation(items: [.user("用户说:「好」"), .assistant(AssistantMessage(text: "嗯", calls: []))])
        let envelope = RequestEnvelope(system: "系统", runtimeContext: "状态", observes: false)
        let expected = ledger.compactedForModel(keepingLatestObservations: 0)
            .reduce(estimator.tokens(of: envelope)) { $0 + estimator.tokens(of: $1) }
        #expect(estimator.nextRequestTokens(ledger, envelope: envelope) == expected)
        let observing = RequestEnvelope(system: "系统", runtimeContext: "状态")
        #expect(estimator.nextRequestTokens(ledger, envelope: observing) == expected + 100)
    }

    @Test("触发线:默认窗口的 80%,达到即触发;非法参数回落到下界与默认比例")
    func budget() {
        let budget = ContextBudget(windowTokens: 1_000)
        #expect(budget.triggerTokens == 800)
        #expect(!budget.reachesTrigger(799))
        #expect(budget.reachesTrigger(800))
        #expect(ContextBudget(windowTokens: 0).windowTokens == 1)
        #expect(ContextBudget(windowTokens: 100, triggerRatio: 1.5).triggerRatio == 0.8)
        #expect(ContextBudget(windowTokens: 100, triggerRatio: 0.5).triggerTokens == 50)
    }

    // MARK: - 估算锚定(ADR-0026 第 3 节)

    /// 造一本带锚点的账:请求配置入账,回复带上请求戳(sentSeqs 指向 `items` 的序号)与用量。
    /// 本套件的估算系数:结构开销 0,所以数字都能手算
    private func anchored(_ items: [ConversationItem], system: String = "系统", tools: [ToolSpec] = [],
                          model: String? = "glm", usage: TokenUsage) throws -> Conversation {
        var ledger = Conversation(items: items)
        let requestSeq = ledger.appendUnchecked(.request(RequestConfig(system: system, tools: tools, model: model)))
        ledger.appendUnchecked(.item(.assistant(AssistantMessage(text: "好")), .append),
                               requestStamp: RequestStamp(requestSeq: requestSeq, sentSeqs: Array(1...items.count),
                                                          runtimeContext: nil),
                               usage: usage)
        return ledger
    }

    @Test("锚定:旧账没有用量,锚定估算与纯估算逐字相同(ADR-0026 第 10 节第 1 步)")
    func oldLedgerWithoutUsageUnchanged() throws {
        let ledger = Conversation(items: [.user("一二三"), .assistant(AssistantMessage(text: "嗯"))])
        let envelope = RequestEnvelope(system: "系统", tools: [ToolSpec(name: "look", description: "看", parameters: [])], observes: false)
        #expect(estimator.calibratedRequestTokens(ledger, envelope: envelope) == estimator.nextRequestTokens(ledger, envelope: envelope))
        #expect(estimator.calibrationScale(ledger, envelope: envelope) == nil)
        // 带用量但没带请求戳的回复(旧格式)也不当锚点
        var noStamp = Conversation(items: [.user("一二三")])
        noStamp.appendUnchecked(.item(.assistant(AssistantMessage(text: "好")), .append), usage: TokenUsage(input: 22, output: 5))
        #expect(estimator.calibrationScale(noStamp, envelope: RequestEnvelope(system: "系统", observes: false)) == nil)
    }

    @Test("锚定:系数 = 真实输入 ÷ 那次请求的估算量,当前估算 = 系数 × 纯估算")
    func calibratesWithKnownUsage() throws {
        // 手算(结构开销 0):头部 = 系统「系统」2 + 工具(look 2 + 看 1)= 5;锚点那次只发了 user「一二三四五六」6
        // → 那次的估算量 11,记的真实输入 22 → 系数 2。纯估算还含锚点回复自己那条(「好」1):5 + 6 + 1 = 12 → 锚定 24
        let tools = [ToolSpec(name: "look", description: "看", parameters: [])]
        let ledger = try anchored([.user("一二三四五六")], system: "系统", tools: tools, usage: TokenUsage(input: 22, output: 5))
        let envelope = RequestEnvelope(system: "系统", tools: tools, observes: false)
        #expect(estimator.calibrationScale(ledger, envelope: envelope) == 2.0)
        #expect(estimator.calibratedRequestTokens(ledger, envelope: envelope) == 24)
        // 纯估算本身没变,还是 12
        #expect(estimator.nextRequestTokens(ledger, envelope: envelope) == 12)
    }

    @Test("锚点只在请求头没变时才用:system 或 tools 对不上回到纯估算(收尾一问不带工具也落在这条)")
    func headerMismatchFallsBack() throws {
        let tools = [ToolSpec(name: "look", description: "看", parameters: [])]
        let ledger = try anchored([.user("一二三四五六")], system: "系统", tools: tools, usage: TokenUsage(input: 22, output: 5))
        #expect(estimator.calibrationScale(ledger, envelope: RequestEnvelope(system: "系统", tools: tools, observes: false)) == 2.0)
        #expect(estimator.calibrationScale(ledger, envelope: RequestEnvelope(system: "别的系统", tools: tools, observes: false)) == nil)
        let otherTools = [ToolSpec(name: "click", description: "点", parameters: [])]
        #expect(estimator.calibrationScale(ledger, envelope: RequestEnvelope(system: "系统", tools: otherTools, observes: false)) == nil)
        #expect(estimator.calibrationScale(ledger, envelope: RequestEnvelope(system: "系统", tools: [], observes: false)) == nil)
    }

    @Test("锚点的模型与最近发请求用的模型对不上就不用:换模型后重记的配置让老系数作废")
    func modelMismatchFallsBack() throws {
        // 无工具:那次请求的估算量 = 系统「系统」2 + user 6 = 8,系数 = 22 ÷ 8
        let ledger = try anchored([.user("一二三四五六")], usage: TokenUsage(input: 22, output: 5))
        let envelope = RequestEnvelope(system: "系统", observes: false)
        #expect(estimator.calibrationScale(ledger, envelope: envelope) == 2.75)
        // 之后换模型发请求:配置变了重记一条,最近一条配置的模型对不上锚点
        var swapped = ledger
        swapped.appendUnchecked(.request(RequestConfig(system: "系统", tools: [], model: "glm-b")))
        #expect(estimator.calibrationScale(swapped, envelope: envelope) == nil)
    }

    @Test("锚点取最近一条带用量的回复:系数按它算")
    func latestAnchorWins() throws {
        var ledger = try anchored([.user("一二三四五六")], usage: TokenUsage(input: 22, output: 5))
        // 再跑一步:配置没变不重记,回复带新的请求戳(这次发了 user + 上条回复)与用量
        ledger.appendUnchecked(.item(.assistant(AssistantMessage(text: "再说")), .append),
                               requestStamp: RequestStamp(requestSeq: 2, sentSeqs: [1, 3], runtimeContext: nil),
                               usage: TokenUsage(input: 36, output: 5))
        // 新锚点:估算量 = 头 2 + 条目(user 6 + 上条回复 1)= 9,系数 = 36 ÷ 9 = 4
        #expect(estimator.calibrationScale(ledger, envelope: RequestEnvelope(system: "系统", observes: false)) == 4.0)
    }

    @Test("系数钳在合理区间(实施定 0.25…4.0),异常用量带偏不了")
    func scaleClamped() throws {
        let envelope = RequestEnvelope(system: "系统", observes: false)
        let huge = try anchored([.user("一二三四五六")], usage: TokenUsage(input: 110, output: 1))
        #expect(estimator.calibrationScale(huge, envelope: envelope) == 4.0)  // 110 ÷ 11 = 10
        let tiny = try anchored([.user("一二三四五六")], usage: TokenUsage(input: 1, output: 1))
        #expect(estimator.calibrationScale(tiny, envelope: envelope) == 0.25)  // 1 ÷ 11 ≈ 0.09
    }

    @Test("锚点不可用:输入为 0、引用的配置或发出的条目不在账上,都回到纯估算")
    func unusableAnchorFallsBack() throws {
        let envelope = RequestEnvelope(system: "系统", observes: false)
        let zero = try anchored([.user("一二三四五六")], usage: TokenUsage(input: 0, output: 3))
        #expect(estimator.calibrationScale(zero, envelope: envelope) == nil)
        // 引用的请求配置不在账上
        var noConfig = Conversation(items: [.user("一二三四五六")])
        noConfig.appendUnchecked(.item(.assistant(AssistantMessage(text: "好")), .append),
                                 requestStamp: RequestStamp(requestSeq: 9, sentSeqs: [1], runtimeContext: nil),
                                 usage: TokenUsage(input: 22, output: 5))
        #expect(estimator.calibrationScale(noConfig, envelope: envelope) == nil)
        // 发出的条目不在账上(#99 没入过账)
        var noItem = Conversation(items: [.user("一二三四五六")])
        let requestSeq = noItem.appendUnchecked(.request(RequestConfig(system: "系统", tools: [], model: "glm")))
        noItem.appendUnchecked(.item(.assistant(AssistantMessage(text: "好")), .append),
                               requestStamp: RequestStamp(requestSeq: requestSeq, sentSeqs: [1, 99], runtimeContext: nil),
                               usage: TokenUsage(input: 22, output: 5))
        #expect(estimator.calibrationScale(noItem, envelope: envelope) == nil)
    }
}
