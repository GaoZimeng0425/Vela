import Foundation
import Testing
@testable import AgentCore

/// 记账(ADR-0024 4.8 第 3 条):按字符估算模型投影 + 系统提示词 + 工具定义 + 状态块 + 新观察余量;触发线 80%。
@Suite("记账")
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
}
