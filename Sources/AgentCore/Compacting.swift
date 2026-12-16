import Foundation

/// 一次请求里账以外的部分(ADR-0024 4.8 第 3 条记账要算它们):开头的系统提示词与工具定义
/// (第 3 步拼摘要请求时原样带上,命中供应商前缀缓存),以及沉在尾部、每步现画的状态块。
/// 由循环在步边界交给压缩检查口。
public struct RequestEnvelope: Sendable, Equatable {
    public let system: String
    public let tools: [ToolSpec]
    /// 这一步要带的状态块 <vela:ctx>(nil = 无),见 `ModelRequest.runtimeContext`
    public let runtimeContext: String?
    /// 这次运行在账上的第一条序号(摘要失败退避用:上次失败早于它,这次运行就可以再试;nil = 不知道)
    public let runFirstSeq: Int?
    /// 这次运行每步会不会采新观察(带传感器的循环为 true;主 Agent 不观察屏幕,为 false——记账不为观察留余量)
    public let observes: Bool

    public init(system: String, tools: [ToolSpec] = [], runtimeContext: String? = nil, runFirstSeq: Int? = nil,
                observes: Bool = true) {
        self.system = system
        self.tools = tools
        self.runtimeContext = runtimeContext
        self.runFirstSeq = runFirstSeq
        self.observes = observes
    }
}

/// 为什么做这次压缩检查。
public enum CompactionReason: String, Sendable, Equatable, Codable {
    /// 步边界例行检查:记账达到触发线才压
    case stepBoundary = "step-boundary"
    /// 模型接口报「上下文超长」(`ContextWindowExceeded`):不看触发线,能压的都压(ADR-0024 4.8 第 3 条强制触发)
    case contextOverflow = "context-overflow"
}

/// 步边界上的压缩检查口(ADR-0024 4.4 第 2 条、4.8 第 3 条):循环本身不懂压缩,
/// 同 `Sensing`、`ToolExecuting` 一样由外部注入。拿到当前的账与这次请求账以外的部分,交回检查之后的账——
/// 不需要压缩就原样交回;压缩只在账尾追加(瘦身短版、检查点等,替换关系由账自己的标记表达)。
/// 循环按序号认多出来的条目:append 条目报 `Appended`,替换条目与压缩记录报 `CompactionAppended`,重记的请求配置报 `RequestAppended`。
/// 动手之前先问「压缩之前」的挂钩(`CompactionWillRun`);上下文超长的强制压缩不问。
public protocol Compacting: Sendable {
    func compact(_ ledger: Conversation, envelope: RequestEnvelope, reason: CompactionReason) async -> Conversation
}

extension Compacting {
    /// 步边界例行检查。
    public func compact(_ ledger: Conversation, envelope: RequestEnvelope) async -> Conversation {
        await compact(ledger, envelope: envelope, reason: .stepBoundary)
    }
}

/// 不压缩(默认):原样交回。
public struct NoCompaction: Compacting {
    public init() {}
    public func compact(_ ledger: Conversation, envelope: RequestEnvelope, reason: CompactionReason) async -> Conversation {
        ledger
    }
}

/// 压缩相关的调试打点(`VELA_DEBUG_EVENTS=1` 时写 stderr,与 `DebugLog.write` 同一开关):
/// 记账数字、摘要失败、账面警告都从这里出,不静默。
func compactionDebugLog(_ line: String) {
    guard ProcessInfo.processInfo.environment["VELA_DEBUG_EVENTS"] == "1" else { return }
    FileHandle.standardError.write(Data(("[vela-compact] " + line + "\n").utf8))
}
