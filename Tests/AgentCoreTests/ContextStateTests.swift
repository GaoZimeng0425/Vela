import Foundation
import Testing
@testable import AgentCore

/// 状态块 v1:<vela:ctx> 的写入/渲染/前台轨迹/循环注入。
@Suite("状态块")
struct ContextStateTests {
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
        #expect(rendered.contains("已知应用: ZCode、微信、Safari"))
    }

    @Test("前台与近期变化:变化记轨迹,不变只更新最新前台")
    func frontmostTrace() async {
        let state = ContextState()
        await state.note(frontmost: "ZCode")
        await state.note(trace: .init(tool: "click", from: "ZCode", to: "Herdr"))
        await state.note(trace: .init(tool: "type_text", from: "Herdr", to: "ZCode"))
        await state.note(frontmost: "ZCode")  // 不变:不新增轨迹
        let rendered = await state.render()
        #expect(rendered.contains("前台: ZCode"))
        #expect(rendered.contains("click 时 ZCode→Herdr"))
        #expect(rendered.contains("type_text 时 Herdr→ZCode"))
    }

    @Test("已发现元素:同 ref 后到覆盖,渲染带来源")
    func refsOverwrite() async {
        let state = ContextState()
        await state.note(refs: [.init(ref: "e280", label: "输入框", source: "输入框")])
        await state.note(refs: [.init(ref: "e280", label: "搜索框", source: "搜索")])  // 同 ref 覆盖
        await state.note(refs: [.init(ref: "e237", label: "后退", source: "问点什么")])
        let rendered = await state.render()
        #expect(rendered.contains("e280「搜索框」(搜「搜索」)"))
        #expect(rendered.contains("e237「后退」(搜「问点什么」)"))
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
        #expect(rendered.contains("前台: Herdr"))
        #expect(rendered.contains("click 时 ZCode→Herdr"))
    }

    @Test("前台未变 → 更新最新前台但不记轨迹")
    func noChangeNoTrace() async throws {
        let front = FlippableFrontmost("ZCode")
        let state = ContextState()
        let executor = ContextTrackingExecutor(inner: OkInner(), state: state, frontmostName: { front.value })
        _ = try await executor.execute(ToolCall(id: "", name: "type_text"))
        let rendered = await state.render()
        #expect(rendered.contains("前台: ZCode"))
        #expect(!rendered.contains("→"))
    }

    @Test("前台读不到(nil)不清旧值")
    func frontmostNilKeeps() async {
        let state = ContextState()
        await state.note(frontmost: "ZCode")
        await state.note(frontmost: nil)
        let rendered = await state.render()
        #expect(rendered.contains("前台: ZCode"))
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
        #expect(rendered.contains("已知应用: ZCode"))
        #expect(!rendered.contains("前台"))
        #expect(!rendered.contains("e1"))
        #expect(!rendered.contains("→"))
    }

    @Test("渲染出口清洗:数据里的换行压平、尖括号替换,不破坏块结构")
    func renderSanitizes() async {
        let state = ContextState()
        await state.note(frontmost: "A\nB")
        await state.note(refs: [.init(ref: "e1", label: "<b>", source: "q")])
        let rendered = await state.render()
        #expect(rendered.contains("前台: A B"))  // 换行→空格
        #expect(rendered.contains("‹b›"))        // 尖括号→书名号
        #expect(!rendered.contains("<b>"))
    }

    @Test("应用清单截尾:超上限丢最老保最新")
    func appsCap() async {
        let state = ContextState()
        await state.note(apps: (1...30).map { "app\($0)" })
        let rendered = await state.render()
        #expect(rendered.contains("app30"))
        #expect(rendered.contains("app7、"))   // 保留最近 24 个(app7-app30)
        #expect(!rendered.contains("app5"))    // 最老的被丢(app5/app6 不是任何保留名的子串)
        #expect(!rendered.contains("app6、"))
    }

    // MARK: - AgentLoop 注入

    /// 记录每轮 system 的假模型(剧本:直接一句收口)。
    private final class SystemCapturingModel: LanguageModel, @unchecked Sendable {
        private let lock = NSLock()
        private var systems: [String] = []
        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            lock.withLock { systems.append(request.system) }
            return AsyncThrowingStream { continuation in
                continuation.yield(.done(AssistantMessage(text: "完成")))
                continuation.finish()
            }
        }
        var captured: [String] { lock.withLock { systems } }
    }

    private struct StaticSensor: Sensing {
        func observe() async -> Observation { Observation(text: "屏幕观察") }
    }

    @Test("循环每轮把现画的 <vela:ctx> 拼进 system;无状态时原样")
    func loopRendersContext() async throws {
        let state = ContextState()
        await state.note(apps: ["ZCode"])
        let withCtx = SystemCapturingModel()
        _ = try await AgentLoop(model: withCtx, tools: OkInner(), sensors: StaticSensor(),
                                system: "提示词", context: state).run(Conversation())
        #expect(withCtx.captured.count == 1)
        #expect(withCtx.captured[0].hasPrefix("提示词"))
        #expect(withCtx.captured[0].contains("<vela:ctx>"))
        #expect(withCtx.captured[0].contains("ZCode"))

        let bare = SystemCapturingModel()
        _ = try await AgentLoop(model: bare, tools: OkInner(), sensors: StaticSensor(),
                                system: "提示词").run(Conversation())
        #expect(bare.captured[0] == "提示词")  // 无状态块 = 原样
    }
}
