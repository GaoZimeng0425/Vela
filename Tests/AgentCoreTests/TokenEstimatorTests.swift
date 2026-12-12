import Foundation
import Testing
@testable import AgentCore

/// 记账(ADR-0024 4.8 第 3 条):按字符估算模型投影 + 系统提示词 + 工具定义;触发线 80%。
@Suite("记账")
struct TokenEstimatorTests {
    private let estimator = TokenEstimator(asciiCharsPerToken: 4, imageTokens: 100, messageOverheadTokens: 0)

    @Test("ASCII 四个码点算一个(向上取整),其余每个码点算一个")
    func textEstimate() {
        #expect(estimator.tokens(of: "") == 0)
        #expect(estimator.tokens(of: "abcd") == 1)
        #expect(estimator.tokens(of: "abcde") == 2)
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
        let preamble = RequestPreamble(system: "中", tools: [ToolSpec(name: "k", description: "", parameters: [])])
        #expect(withOverhead.tokens(of: preamble) == (1 + 4) + (1 + 4))
    }

    @Test("请求估算 = 固定开头 + 模型投影(只算最新一条观察、替换后的短版)")
    func requestEstimate() throws {
        let preamble = RequestPreamble(
            system: "系统", tools: [ToolSpec(name: "look", description: "看", parameters: [ToolParam(type: "string", name: "q", description: "问")])])
        var ledger = Conversation(items: [.observation(Observation(text: "旧旧旧旧")), .user("一二三"), .observation(Observation(text: "新"))])
        #expect(estimator.requestTokens(ledger, preamble: preamble) == estimator.tokens(of: preamble) + 3 + 1)
        try ledger.appendReplacement(.user("一"), covering: [2])
        #expect(estimator.requestTokens(ledger, preamble: preamble) == estimator.tokens(of: preamble) + 1 + 1)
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
