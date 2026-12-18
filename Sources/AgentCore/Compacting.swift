import Foundation
import SessionCore

/// 一次请求里历史以外的部分(ADR-0024 4.8 第 3 条记账要算它们):开头的系统提示词与工具定义
/// (第 3 步拼摘要请求时原样带上,命中供应商前缀缓存),以及沉在尾部、每步现画的状态块。
/// 由循环在步边界交给压缩检查口。
public struct RequestEnvelope: Sendable, Equatable {
    public let system: String
    public let tools: [ToolSpec]
    /// 这一步要带的状态块 <vela:ctx>(nil = 无),见 `ModelRequest.runtimeContext`
    public let runtimeContext: String?
    /// 这次运行在日志上的第一条事件序号(摘要失败退避用:上次失败早于它,这次运行就可以再试;nil = 不知道)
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
    /// 用户手动要压(对话窗口 /compact):不看触发线,能压的都压;摘要失败退避也不拦(用户明说要压,再试一次)。
    /// 保留尾部照旧——账太短、尾部之前没东西时什么都不追加,调用方据「交回 false」认出「没东西可压」。
    /// 不问「压缩之前」挂钩(`CompactionWillRun`,ADR-0028):那是步边界上的点,挂钩替自动压缩说「这次先不压」;
    /// 手动压缩在两次运行之间做,没有步边界,而且是用户本人的明确指令——同上下文超长的强制压缩一样,不给挂钩否决
    case manual

    /// 不看触发线:强制压缩与手动压缩
    public var ignoresTrigger: Bool { self != .stepBoundary }
}

/// 步边界上的压缩检查口(ADR-0024 4.4 第 2 条、4.8 第 3 条):循环本身不懂压缩,
/// 同 `Sensing`、`ToolExecuting` 一样由外部注入。拿到当前的会话日志与这次请求日志以外的部分,把压缩的
/// 结果作为事件追加进日志(瘦身短版是工具结果的替换,摘要是四条压缩事件加一条替换检查点的用户消息)。
/// 交回给模型的历史有没有变(瘦掉了、盖掉了条目)。
/// 动手之前先问「压缩之前」的挂钩(`CompactionWillRun`);上下文超长的强制压缩与手动压缩不问。
public protocol Compacting: Sendable {
    /// - Parameter turn: 这次压缩归属的轮号;手动压缩在两次运行之间做,没有轮,传 nil。
    func compact(_ session: SessionLog, turn: Int?, envelope: RequestEnvelope, reason: CompactionReason) async -> Bool
}

/// 切换期间保留(ADR-0033 第 11.8 节):还没改写的运行器按旧签名给手动压缩一本旧账。新压缩只在会话日志上追加,
/// 不认识账——这里原样交回(运行器据「没新增条目」认出「没东西可压」),戊块改写运行器时删。
public extension Compacting {
    func compact(_ ledger: Conversation, envelope: RequestEnvelope, reason: CompactionReason) async -> Conversation {
        ledger
    }
}

/// 不压缩(默认):什么都不动。
public struct NoCompaction: Compacting {
    public init() {}
    public func compact(_ session: SessionLog, turn: Int?, envelope: RequestEnvelope, reason: CompactionReason) async -> Bool {
        false
    }
}

/// 压缩相关的调试打点(`VELA_DEBUG_EVENTS=1` 时写 stderr,与 `DebugLog.write` 同一开关):
/// 记账数字、摘要失败都从这里出,不静默。
func compactionDebugLog(_ line: String) {
    guard ProcessInfo.processInfo.environment["VELA_DEBUG_EVENTS"] == "1" else { return }
    FileHandle.standardError.write(Data(("[vela-compact] " + line + "\n").utf8))
}
