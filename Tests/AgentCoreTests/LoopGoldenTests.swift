import Foundation
import Testing
@testable import AgentCore

/// 循环改成事件实例(ADR-0028 第 8 节第 1 步)的验收:只重排、行为不变。改循环之前先用旧代码跑一遍这组固定剧本,
/// 把每一步发出的请求、账上的每一条、播报的先后录成样本(`Fixtures/LoopGolden/`);之后每跑一遍都与样本逐字对照。
/// 样本过期要重录时设 `VELA_RECORD_LOOP_GOLDEN=1` 跑一次——重录等于换了基准,提交说明里要写明为什么行为该变。
@Suite("循环:改前改后的对照样本", .timeLimit(.minutes(1)))
struct LoopGoldenTests {
    /// 替身用的错。留在这个套件里:对照样本记的是它出错时的原话,带着完整的类型名,挪了位置样本就对不上
    struct Boom: Error {}

    // MARK: - 样本文件

    private static let directory = URL(fileURLWithPath: #filePath)  // Tests/AgentCoreTests/本文件
        .deletingLastPathComponent().appendingPathComponent("Fixtures/LoopGolden")
    private static let recording = ProcessInfo.processInfo.environment["VELA_RECORD_LOOP_GOLDEN"] == "1"

    private func golden(_ name: String, _ build: (inout Rig) -> Void) async {
        var rig = Rig(model: ScriptedLoopModel([]))
        build(&rig)
        let actual = await Self.lines(rig)
        let url = Self.directory.appendingPathComponent("\(name).txt")
        if Self.recording {
            try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: url)
            try? (actual.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
            return
        }
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let recorded = text.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
        #expect(actual == recorded)
    }

    // MARK: - 跑一遍,录成行

    /// 一场剧本的配置
    private struct Rig {
        var model: any LanguageModel
        var tools: any ToolExecuting = ScriptedTools(specs: [])
        var sensors: (any Sensing)?
        var system = "sys"
        var maxSteps = 30
        /// 这些工具声明「不用先看最新屏幕」:几个可以排在同一步、挨个执行(ADR-0026 第 7 节)。其余按默认,
        /// 一步只做第一个会改屏幕的动作
        var calm: Set<String> = []
        var context: (any RuntimeContextProviding)?
        var memoryCatalog: (any RuntimeContextProviding)?
        var inbox: AgentInbox?
        var compactor: any Compacting = NoCompaction()
        var modelName: String? = "glm"
        var runFirstSeq: Int? = 1
        var start = Conversation(items: [.user("任务")])
    }

    /// 把记下的播报写成行
    private static func describe(_ event: Broadcast) -> String {
            switch event {
            case .thinking(let step): "event\tthinking\t\(step)"
            case .textDelta(let text): "event\ttextDelta\t\(json(text))"
            case .executing(let step, let call): "event\texecuting\t\(step)\t\(json(call))"
            case .toolFinished(let call, let result): "event\ttoolFinished\t\(json(call))\t\(json(result))"
            case .appended(let entry): "event\tappended\t\(json(entry))"
            case .inputRead(let message, let seq): "event\tinputRead\t\(seq)\t\(json(message))"
            case .requestAppended(let entry): "event\trequestAppended\t\(json(entry))"
            case .compactionAppended(let entry): "event\tcompactionAppended\t\(json(entry))"
            }
    }

    private static func json(_ value: some Encodable) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: (try? encoder.encode(value)) ?? Data("编码失败".utf8), as: UTF8.self)
    }

    private struct RequestDump: Encodable {
        let system: String
        let items: [ConversationItem]
        let tools: [ToolSpec]
        let runtimeContext: String?
        init(_ request: ModelRequest) {
            system = request.system
            items = request.items
            tools = request.tools
            runtimeContext = request.runtimeContext
        }
    }

    private struct OutcomeDump: Encodable {
        let finalText: String
        let lastToolOK: Bool
        let hitStepLimit: Bool
        let stuck: Bool
        /// 下面三项只在不是默认值时写(ADR-0026 4.2、第 8 节):没变的行为,样本逐字不变
        let truncated: Bool?
        let droppedCalls: Int?
        let stuckReason: String?
        init(_ outcome: LoopOutcome) {
            finalText = outcome.finalText
            lastToolOK = outcome.lastToolOK
            hitStepLimit = outcome.hitStepLimit
            stuck = outcome.stuck
            truncated = outcome.truncated ? true : nil
            droppedCalls = outcome.droppedCalls > 0 ? outcome.droppedCalls : nil
            stuckReason = outcome.stuckReason?.rawValue
        }
    }

    private struct AbortDump: Encodable {
        let reason: String
        let underlying: String
        init(_ aborted: LoopAborted) {
            reason = aborted.reason
            underlying = String(describing: type(of: aborted.underlying))
        }
    }

    private static func lines(_ rig: Rig) async -> [String] {
        // 照生产里的接法组装:请求尾部的两个挂钩、空转识别、一步多调用的规则(内置挂钩),再挂记播报的
        let events = LoopEvents().tail(rig.context, catalog: rig.memoryCatalog)
        SpinDetection(events)
        CallRule(events)
        let tape = Broadcast.recording(on: events)
        var tools = rig.tools
        if !rig.calm.isEmpty, let scripted = tools as? ScriptedTools {
            tools = ScriptedTools(specs: scripted.specs.map(\.name), behavior: scripted.behavior, calm: rig.calm)
        }
        var out: [String] = []
        let loop = AgentLoop(model: rig.model, tools: tools, sensors: rig.sensors, system: rig.system, maxSteps: rig.maxSteps,
                             inbox: rig.inbox, compactor: rig.compactor, modelName: rig.modelName, runFirstSeq: rig.runFirstSeq,
                             events: events)
        do {
            let outcome = try await loop.run(rig.start)
            out.append("outcome\t" + json(OutcomeDump(outcome)))
            out += outcome.conversation.entries.map { "entry\t" + json($0) }
        } catch let aborted as LoopAborted {
            out.append("abort\t" + json(AbortDump(aborted)))
            out += aborted.conversation.entries.map { "entry\t" + json($0) }
        } catch {
            out.append("unexpected\t\(error)")
        }
        out += (rig.model as? ScriptedLoopModel)?.requests.enumerated().map { "request\t\($0.offset)\t" + json(RequestDump($0.element)) } ?? []
        out += tape.all.map(Self.describe)
        out += (rig.compactor as? ScriptedCompactor)?.log ?? []
        return out
    }

    // MARK: - 剧本

    private static let screenTools = ["look", "click", "type_text"]

    @Test("纯对话:一轮收口")
    func talk() async {
        await golden("talk") { $0.model = ScriptedLoopModel([.say("十月十九")]) }
    }

    @Test("多步:每步重采观察,状态块与记忆目录每步现画,工具结果按调用 id 回喂")
    func multiStep() async {
        await golden("multiStep") { rig in
            rig.model = ScriptedLoopModel([.call("c1", "look", text: "先看", deltas: ["先", "看"]), .call("c2", "click"), .say("都办好了", deltas: ["好"])])
            rig.tools = ScriptedTools(specs: Self.screenTools)
            rig.sensors = ScriptedScreen()
            rig.context = ScriptedTail(["状态一", "状态二", "状态三"])
            rig.memoryCatalog = ScriptedTail(["目录一", "目录二"])
        }
    }

    @Test("插队:执行中到的插话下一个步边界读到;模型收口时格里有话就再走一步")
    func steer() async {
        await golden("steer") { rig in
            let inbox = AgentInbox()
            let model = ScriptedLoopModel([.call("c1", "click"), .call("c2", "look"), .say("先回"), .say("再回")])
            model.onStep = { step in
                if step == 2 {
                    inbox.steer(InboxMessage(id: "s1", text: "插一句"))
                    inbox.steer(InboxMessage(id: "s2", text: "再插一句"))
                }
                if step == 3 { inbox.steer(InboxMessage(id: "s3", text: "第三句")) }
            }
            rig.model = model
            rig.tools = ScriptedTools(specs: Self.screenTools)
            rig.inbox = inbox
        }
    }

    @Test("上下文超长:强制压缩后重发,重发带同一份尾部")
    func overflow() async {
        await golden("overflow") { rig in
            rig.model = ScriptedLoopModel([.call("c1", "look"), .overflow, .say("完成")])
            rig.tools = ScriptedTools(specs: Self.screenTools)
            rig.sensors = ScriptedScreen()
            rig.context = ScriptedTail(["状态"])
            rig.memoryCatalog = ScriptedTail(["目录"])
            rig.compactor = ScriptedCompactor(slimOnOverflow: true)
        }
    }

    @Test("步边界瘦身:替换条目入账,之后重记一条请求配置")
    func slimAtBoundary() async {
        await golden("slimAtBoundary") { rig in
            rig.model = ScriptedLoopModel([.call("c1", "look"), .call("c2", "click"), .say("好")])
            rig.tools = ScriptedTools(specs: Self.screenTools)
            rig.sensors = ScriptedScreen()
            rig.compactor = ScriptedCompactor(slimAt: [2])
        }
    }

    @Test("连着被拦:第 3 步之后原地打转收口")
    func stuck() async {
        await golden("stuck") { rig in
            rig.model = ScriptedLoopModel([.call("c1", "click"), .call("c2", "click"), .call("c3", "click"), .call("c4", "click"), .say("收口")])
            rig.tools = ScriptedTools(specs: Self.screenTools, behavior: ["click": .refused("未执行:前台守卫拦下")])
        }
    }

    @Test("读进插话后重数:第 5 步收口")
    func stuckAfterSteer() async {
        await golden("stuckAfterSteer") { rig in
            let inbox = AgentInbox()
            let model = ScriptedLoopModel((1...6).map { .call("c\($0)", "click") } + [.say("收口")])
            model.onStep = { step in if step == 2 { inbox.steer(InboxMessage(id: "s", text: "换个做法")) } }
            rig.model = model
            rig.tools = ScriptedTools(specs: Self.screenTools, behavior: ["click": .refused("未执行:前台守卫拦下")])
            rig.inbox = inbox
        }
    }

    @Test("一步只做一个会改屏幕的动作:第二个调用回未执行")
    func batchLimit() async {
        await golden("batchLimit") { rig in
            rig.model = ScriptedLoopModel([.calls([("a", "click"), ("b", "type_text")]), .say("好")])
            rig.tools = ScriptedTools(specs: Self.screenTools)
        }
    }

    @Test("不用看最新屏幕的调用:几个排在同一步,挨个执行")
    func calmCallsRunInTurn() async {
        await golden("calmCallsRunInTurn") { rig in
            rig.model = ScriptedLoopModel([.calls([("a", "click"), ("b", "click")], text: "做两件"), .say("好")])
            rig.tools = ScriptedTools(specs: Self.screenTools)
            rig.calm = Set(Self.screenTools)
        }
    }

    // 同时跑的那一批不进对照样本:几个调用谁先执行完由调度定,播报的先后不固定(`LoopBatchTests` 用能排先后顺序的替身测)

    @Test("输出被截断:回复入账,调用全部不留,这一轮按「输出被截断」收尾")
    func truncated() async {
        await golden("truncated") { rig in
            let call = ToolCall(id: "a", name: "click", args: [:])
            rig.model = ScriptedLoopModel([.truncated(AssistantMessage(text: "先看一眼", calls: [call]), deltas: ["先", "看"])])
            rig.tools = ScriptedTools(specs: Self.screenTools)
        }
    }

    @Test("接口回报了用量:挂在回复那条账上,与请求戳并列")
    func usageOnLedger() async {
        await golden("usageOnLedger") { rig in
            var beat = ScriptedBeat.call("c1", "look")
            beat.usage = TokenUsage(input: 2_400, output: 80, cachedInput: 2_100)
            rig.model = ScriptedLoopModel([beat, .say("好")])
            rig.tools = ScriptedTools(specs: Self.screenTools)
        }
    }

    @Test("同参数重复:执行到第 3 次,第 4 次起拦下;再连着 3 步没执行,按原地打转收口,原因是同参数重复")
    func repeatedCall() async {
        await golden("repeatedCall") { rig in
            rig.model = ScriptedLoopModel(Array(repeating: .call("c", "click"), count: 8) + [.say("收口")])
            rig.tools = ScriptedTools(specs: Self.screenTools)
        }
    }

    @Test("同一个工具连着失败 3 次:按原地打转收口,原因是连续失败")
    func repeatedFailure() async {
        await golden("repeatedFailure") { rig in
            rig.model = ScriptedLoopModel((1...8).map { .call("c\($0)", "click") } + [.say("收口")])
            rig.tools = ScriptedTools(specs: Self.screenTools, behavior: ["click": .failed("没干成")])
        }
    }

    @Test("同一步里调用 id 重复:改写成「原 id_序号」")
    func duplicateIDs() async {
        await golden("duplicateIDs") { rig in
            rig.model = ScriptedLoopModel([.call("x", "click"), .call("x", "look"), .say("好")])
            rig.tools = ScriptedTools(specs: Self.screenTools)
        }
    }

    @Test("模型出错:按模型出错收尾,带回已入账的部分")
    func modelError() async {
        await golden("modelError") { rig in
            rig.model = ScriptedLoopModel([.say("先说"), .modelFails])
            rig.sensors = ScriptedScreen()
        }
    }

    @Test("工具抛错:这个调用与同批余下都配对,按工具出错收尾")
    func toolError() async {
        await golden("toolError") { rig in
            rig.model = ScriptedLoopModel([.calls([("a", "click"), ("b", "click")])])
            rig.tools = ScriptedTools(specs: Self.screenTools, behavior: ["click": .throwsOther])
            rig.calm = Set(Self.screenTools)
        }
    }

    @Test("放行被拒:被拒的调用与同批余下都有配对结果")
    func gateDenied() async {
        await golden("gateDenied") { rig in
            rig.model = ScriptedLoopModel([.calls([("a", "click"), ("b", "click")])])
            rig.tools = ScriptedTools(specs: Self.screenTools, behavior: ["click": .gateDenied("终端里的回车需要放行")])
            rig.calm = Set(Self.screenTools)
        }
    }

    @Test("执行中被停止:真实结果入账后按打断收尾")
    func cancelledDuringTool() async {
        await golden("cancelledDuringTool") { rig in
            rig.model = ScriptedLoopModel([.calls([("a", "click"), ("b", "click")])])
            rig.tools = ScriptedTools(specs: Self.screenTools, behavior: ["click": .cancelled("已被打断")])
            rig.calm = Set(Self.screenTools)
        }
    }

    @Test("步数用尽:执行满 maxSteps 步后强制收口")
    func stepLimit() async {
        await golden("stepLimit") { rig in
            rig.model = ScriptedLoopModel([.call("c", "click", text: "再来")])
            rig.tools = ScriptedTools(specs: Self.screenTools)
            rig.maxSteps = 3
        }
    }

    @Test("同批里一个失败不拦其余的:前一个失败了,后一个照常执行")
    func failureDoesNotBlock() async {
        await golden("failureDoesNotBlock") { rig in
            rig.model = ScriptedLoopModel([.calls([("a", "click"), ("b", "look")], text: "做两件"), .say("好")])
            rig.tools = ScriptedTools(specs: Self.screenTools, behavior: ["click": .failed("没干成")])
            rig.calm = Set(Self.screenTools)
        }
    }

    @Test("不带模型名、不传运行起始序号:默认参数")
    func bare() async {
        await golden("bare") { rig in
            rig.model = ScriptedLoopModel([.say("好")])
            rig.modelName = nil
            rig.runFirstSeq = nil
        }
    }
}
