import Foundation
import Testing
import SessionCore
@testable import AgentCore

/// 状态块 v1:<vela:ctx> 的写入/渲染/前台轨迹/循环注入。
@Suite("状态块", .timeLimit(.minutes(1)))
struct ContextStateTests {

    // AgentCore 与 SessionCore 都有 `AssistantMessage`、`TokenUsage`:这里说的是 provider 层那一对(AgentCore 的)
    typealias AssistantMessage = AgentCore.AssistantMessage
    typealias TokenUsage = AgentCore.TokenUsage
    // MARK: - ContextState

    @Test("空状态渲染为空串(不拼块)")
    func emptyRendersNothing() async {
        let state = ContextState()
        let rendered = await state.render()
        #expect(rendered.isEmpty)
    }

    @Test("应用名去重保序进块")
    func appsDedup() async {
        let state = ContextState()
        await state.note(apps: ["ZCode", "微信"])
        await state.note(apps: ["ZCode", "Safari"])
        let rendered = await state.render()
        #expect(rendered.contains(#""apps":["ZCode","微信","Safari"]"#))
    }

    @Test("前台与近期变化:变化记轨迹,不变只更新最新前台")
    func frontmostTrace() async {
        let state = ContextState()
        await state.note(frontmost: "ZCode")
        await state.note(trace: .init(tool: "click", from: "ZCode", to: "Herdr"))
        await state.note(trace: .init(tool: "type_text", from: "Herdr", to: "ZCode"))
        await state.note(frontmost: "ZCode")  // 不变:不新增轨迹
        let rendered = await state.render()
        #expect(rendered.contains(#""frontmost":"ZCode""#))
        #expect(rendered.contains(#""from":"ZCode","to":"Herdr","tool":"click""#))       // sortedKeys 字母序
        #expect(rendered.contains(#""from":"Herdr","to":"ZCode","tool":"type_text""#))
    }

    @Test("已发现元素:同 ref 后到覆盖,渲染带来源")
    func refsOverwrite() async {
        let state = ContextState()
        await state.note(refs: [.init(ref: "e280", label: "输入框", source: "输入框")])
        await state.note(refs: [.init(ref: "e280", label: "搜索框", source: "搜索")])  // 同 ref 覆盖
        await state.note(refs: [.init(ref: "e237", label: "后退", source: "问点什么")])
        let rendered = await state.render()
        #expect(rendered.contains(#""label":"搜索框","ref":"e280","source":"搜索""#))     // sortedKeys 字母序
        #expect(rendered.contains(#""label":"后退","ref":"e237","source":"问点什么""#))
        #expect(!rendered.contains("输入框"))  // 旧标签被覆盖
    }

    // MARK: - ContextTrackingExecutor

    private struct OkInner: ToolExecuting {
        let specs: [ToolSpec] = []
        func execute(_ call: ToolCall) async throws -> ToolResult { .success("ok") }
    }

    /// 可翻面的前台名。
    private final class FlippableFrontmost: @unchecked Sendable {
        private let lock = NSLock()
        private var name: String
        init(_ name: String) { self.name = name }
        func flip(to newName: String) { lock.withLock { name = newName } }
        var value: String? { lock.withLock { name } }
    }

    /// 执行时翻面前台的内层(恰好跑在装饰器的 before/after 两次采样之间,确定性)。
    private struct FlippingInner: ToolExecuting {
        let specs: [ToolSpec] = []
        let flip: @Sendable () -> Void
        func execute(_ call: ToolCall) async throws -> ToolResult {
            flip()
            return .success("ok")
        }
    }

    @Test("动作前后前台变化 → 记轨迹并更新最新前台")
    func changeNoted() async throws {
        let front = FlippableFrontmost("ZCode")
        let state = ContextState()
        // 模拟:点击执行期间前台被别的应用抢走
        let executor = ContextTrackingExecutor(
            inner: FlippingInner(flip: { front.flip(to: "Herdr") }),
            state: state, frontmostName: { front.value })
        _ = try await executor.execute(ToolCall(id: "", name: "click"))
        let rendered = await state.render()
        #expect(rendered.contains(#""frontmost":"Herdr""#))
        #expect(rendered.contains(#""from":"ZCode","to":"Herdr""#))
    }

    @Test("前台未变 → 更新最新前台但不记轨迹")
    func noChangeNoTrace() async throws {
        let front = FlippableFrontmost("ZCode")
        let state = ContextState()
        let executor = ContextTrackingExecutor(inner: OkInner(), state: state, frontmostName: { front.value })
        _ = try await executor.execute(ToolCall(id: "", name: "type_text"))
        let rendered = await state.render()
        #expect(rendered.contains(#""frontmost":"ZCode""#))
        #expect(!rendered.contains("changes"))
    }

    @Test("动作目标另列 target:轨迹仍按系统真实前台记(前台被抢走的线索不丢)")
    func targetSeparateFromFrontmostTrace() async throws {
        let front = FlippableFrontmost("备忘录")
        let state = ContextState()
        let executor = ContextTrackingExecutor(
            inner: FlippingInner(flip: { front.flip(to: "Slack") }),
            state: state, frontmostName: { front.value }, targetName: { "备忘录" })
        _ = try await executor.execute(ToolCall(id: "", name: "click"))
        let rendered = await state.render()
        #expect(rendered.contains(#""target":"备忘录""#))
        #expect(rendered.contains(#""frontmost":"Slack""#))
        #expect(rendered.contains(#""from":"备忘录","to":"Slack""#))
        await state.beginNewConversation()
        #expect(!(await state.render()).contains("target"))
    }

    @Test("前台读不到(nil)不清旧值")
    func frontmostNilKeeps() async {
        let state = ContextState()
        await state.note(frontmost: "ZCode")
        await state.note(frontmost: nil)
        let rendered = await state.render()
        #expect(rendered.contains(#""frontmost":"ZCode""#))
    }

    @Test("新链重置任务态(轨迹/元素/前台),已知应用保留")
    func newConversationReset() async {
        let state = ContextState()
        await state.note(apps: ["ZCode"])
        await state.note(frontmost: "ZCode")
        await state.note(trace: .init(tool: "click", from: "ZCode", to: "Herdr"))
        await state.note(refs: [.init(ref: "e1", label: "输入框", source: "输入框")])
        await state.beginNewConversation()
        let rendered = await state.render()
        #expect(rendered.contains(#""apps":["ZCode"]"#))
        #expect(!rendered.contains("frontmost"))
        #expect(!rendered.contains("e1"))
        #expect(!rendered.contains("changes"))
    }

    @Test("渲染是合法 JSON 且可解析回来:换行压平、引号正确转义")
    func renderParsesBack() async throws {
        let state = ContextState()
        await state.note(frontmost: "A\nB")
        await state.note(refs: [.init(ref: "e1", label: "含\"引号\"的标签", source: "q")])
        let rendered = await state.render()
        #expect(rendered.contains(#""frontmost":"A B""#))  // 换行→空格(省 token)
        // 抽出标签之间的 JSON 并解析回来——终局形态的往返保障
        let json = rendered
            .replacingOccurrences(of: "<vela:ctx>\n", with: "")
            .replacingOccurrences(of: "\n</vela:ctx>", with: "")
        let object = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(object["frontmost"] as? String == "A B")
        let refs = try #require(object["refs"] as? [[String: String]])
        #expect(refs.first?["label"] == "含\"引号\"的标签")
        // 单行不变量(评审 F1):块恰好三个换行段(标签行/单行 JSON/结束行),结束标记恰一次
        #expect(rendered.components(separatedBy: "\n").count == 3)
        #expect(rendered.components(separatedBy: "</vela:ctx>").count - 1 == 1)
    }

    @Test("应用清单截尾:超上限丢最老保最新")
    func appsCap() async {
        let state = ContextState()
        await state.note(apps: (1...30).map { "app\($0)" })
        let rendered = await state.render()
        #expect(rendered.contains("app30"))
        #expect(rendered.contains("app7\""))    // 保留最近 24 个(app7-app30)
        #expect(!rendered.contains("app5"))     // 最老的被丢(app5/app6 不是任何保留名的子串)
        #expect(!rendered.contains("app6\""))
    }

    // MARK: - AgentLoop 注入

    /// 记录每轮请求的假模型(剧本:直接一句收口)。
    private final class RequestCapturingModel: LanguageModel, @unchecked Sendable {
        struct Seen: Equatable { let system: String; let runtimeContext: String? }
        private let lock = NSLock()
        private var requests: [Seen] = []
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            lock.withLock { requests.append(.init(system: request.system, runtimeContext: request.runtimeContext)) }
            return AsyncThrowingStream { continuation in
                continuation.yield(.done(AssistantMessage(text: "完成")))
                continuation.finish()
            }
        }
        var captured: [Seen] { lock.withLock { requests } }
    }

    private struct StaticSensor: Sensing {
        func observe() async -> Observation { Observation(text: "屏幕观察") }
    }

    @Test("状态块经 runtimeContext 出请求、不进 system;无状态时为 nil")
    func loopRendersContext() async throws {
        let state = ContextState()
        await state.note(apps: ["ZCode"])
        let withCtx = RequestCapturingModel()
        _ = try await AgentLoop(model: withCtx, tools: OkInner(), sensors: StaticSensor(),
                                system: "提示词", events: LoopEvents().tail(state)).run(try makeSession())
        #expect(withCtx.captured.count == 1)
        #expect(withCtx.captured[0].system == "提示词")  // system 保持纯静态(前缀缓存友好)
        #expect(withCtx.captured[0].runtimeContext?.contains("<vela:ctx>") == true)
        #expect(withCtx.captured[0].runtimeContext?.contains("ZCode") == true)

        let bare = RequestCapturingModel()
        _ = try await AgentLoop(model: bare, tools: OkInner(), sensors: StaticSensor(),
                                system: "提示词").run(try makeSession())
        #expect(bare.captured[0].runtimeContext == nil)  // 无状态块 = 不带
    }
}
