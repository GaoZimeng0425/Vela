/// 上下文占了窗口多少(ADR-0026 第 3 节):对话窗口顶栏容量条的数据。
/// 口径:主 Agent 最近一次请求的输入(含命中缓存的部分)÷ 模型的上下文窗口
public struct ContextUsage: Equatable, Sendable {
    public let used: Int
    public let window: Int
    /// 输入里命中缓存的百分数;接口没报缓存(或这次没有输入)是 nil,报了 0 就是 0
    public let cachedPercent: Int?

    public init(used: Int, window: Int, cachedPercent: Int?) {
        self.used = used
        self.window = window
        self.cachedPercent = cachedPercent
    }

    /// 占用比例,夹在 0…1(换了窗口更小的模型时,上一次的输入可能比窗口大)
    public var fraction: Double { min(max(Double(used) / Double(max(1, window)), 0), 1) }
}
