import Foundation

/// 会话级已知事实(状态块 v1):工具回执驱动写入,每轮发请求前渲染成 <vela:ctx>
/// 拼进 system 尾部——**不进对话历史,永远只有现画的这一份**(不靠被记住,靠每轮重生)。
/// 一个事实一处:慢变事实(已知应用/前台/已发现元素)归这里;易变事实(屏幕内容)
/// 仍归每轮观察,绝不缓存。已发现元素是路标不是担保:引用照样走失效检查。
public actor ContextState {
    /// 前台变化一条(动作回执):哪个工具执行期间、从谁变到谁。
    public struct Trace: Sendable, Equatable {
        public let tool: String
        public let from: String
        public let to: String
        public init(tool: String, from: String, to: String) {
            self.tool = tool; self.from = from; self.to = to
        }
    }

    /// 已发现元素一条(ref 编号 + 标签 + 来源搜索词)。
    public struct KnownRef: Sendable, Equatable {
        public let ref: String
        public let label: String
        public let source: String
        public init(ref: String, label: String, source: String) {
            self.ref = ref; self.label = label; self.source = source
        }
    }

    private var apps: [String] = []
    private var frontmost: String?
    private var trace: [Trace] = []
    private var refs: [KnownRef] = []

    private let maxApps = 24
    private let maxTrace = 3
    private let maxRefs = 8

    public init() {}

    // MARK: - 回执写入

    /// 已知应用名(去重保序,超出截尾——先到的先留)。
    public func note(apps newApps: [String]) {
        for name in newApps where !name.isEmpty && !apps.contains(name) {
            apps.append(name)
        }
        if apps.count > maxApps { apps.removeFirst(apps.count - maxApps) }
    }

    /// 最新已知前台(动作回执更新;nil = 读不到,不清旧值)。
    public func note(frontmost name: String?) {
        guard let name, !name.isEmpty else { return }
        frontmost = name
    }

    public func note(trace entry: Trace) {
        trace.append(entry)
        if trace.count > maxTrace { trace.removeFirst(trace.count - maxTrace) }
    }

    /// 已发现元素(同 ref 后到覆盖,保最近 maxRefs 条)。
    public func note(refs newRefs: [KnownRef]) {
        for ref in newRefs {
            refs.removeAll { $0.ref == ref.ref }
            refs.append(ref)
        }
        if refs.count > maxRefs { refs.removeFirst(refs.count - maxRefs) }
    }

    // MARK: - 生命周期

    /// 新对话开新链:任务态(前台轨迹/已发现元素/最新前台)丢弃;已知应用保留(机器事实,与任务无关)。
    public func beginNewConversation() {
        frontmost = nil
        trace.removeAll()
        refs.removeAll()
    }

    // MARK: - 渲染(每轮现画)

    /// 渲染出口统一清洗(评审 P2-1):换行/回车→空格、剥尖括号(防破坏 <vela:ctx> 块结构)、截长。
    private static func sanitized(_ raw: String, limit: Int) -> String {
        let flat = raw
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "<", with: "‹")
            .replacingOccurrences(of: ">", with: "›")
        return String(flat.prefix(limit))
    }

    /// 渲染成 <vela:ctx> 块;什么都没有时返回空串(不拼)。
    public func render() -> String {
        var lines: [String] = []
        if let frontmost {
            let changes = trace.map { "\(Self.sanitized($0.tool, limit: 20)) 时 \(Self.sanitized($0.from, limit: 40))→\(Self.sanitized($0.to, limit: 40))" }
                .joined(separator: ";")
            lines.append("前台: \(Self.sanitized(frontmost, limit: 40))" + (changes.isEmpty ? "" : "(近期变化: \(changes))"))
        }
        if !apps.isEmpty {
            lines.append("已知应用: " + apps.map { Self.sanitized($0, limit: 40) }.joined(separator: "、"))
        }
        if !refs.isEmpty {
            let rendered = refs.map {
                "\(Self.sanitized($0.ref, limit: 8))「\(Self.sanitized($0.label, limit: 24))」(搜「\(Self.sanitized($0.source, limit: 20))」)"
            }.joined(separator: "、")
            lines.append("已发现元素: " + rendered)
        }
        guard !lines.isEmpty else { return "" }
        return "<vela:ctx>\n" + lines.joined(separator: "\n") + "\n</vela:ctx>"
    }
}

/// 前台轨迹装饰器:每个工具调用前后各采一次前台名,变化记进 ContextState,
/// 最新前台(即使没变)也更新——模型每轮都能看到「上一个动作后前台是谁」。
/// 前台被浮窗/覆盖层抢走时(如 Herdr 盖在点击点上),这条轨迹是模型唯一的即时线索。
public actor ContextTrackingExecutor: ToolExecuting {
    public nonisolated let specs: [ToolSpec]
    private let inner: any ToolExecuting
    private let state: ContextState
    private let frontmostName: @Sendable () -> String?

    public init(inner: any ToolExecuting, state: ContextState, frontmostName: @escaping @Sendable () -> String?) {
        self.specs = inner.specs
        self.inner = inner
        self.state = state
        self.frontmostName = frontmostName
    }

    public func execute(_ call: ToolCall) async throws -> ToolResult {
        let before = frontmostName()
        let result = try await inner.execute(call)
        let after = frontmostName()
        await state.note(frontmost: after)
        if let before, let after, before != after {
            await state.note(trace: .init(tool: call.name, from: before, to: after))
        }
        return result
    }
}
