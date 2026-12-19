import Foundation

/// 写得慢的报告:ADR-0024 4.7 第 8 条的「计时」在新落盘路径上的样子。旧格式给每一行记「排进写入队列 → 开始写」
/// 的三个时刻;新路径里写入不挡会话(事件先进写缓冲,批窗口到期或显式排空时落盘),所以只在一批事件从进缓冲
/// (直接追加的:排进变更链)到落盘超过阈值时报一行,写明等在哪一段。只报不存,不改文件格式。
public struct SessionWriteTiming: Sendable {
    /// 钟与阈值:生产给墙钟,测试给可手拨的钟(与投影缓存共用同一个时钟口子)。
    public var clock: any ProjectionCacheClock = ProjectionCacheWallClock()
    /// 超过它才报(毫秒);与旧格式行上的 `slowAfter` 同一个数。
    public var slowAfterMilliseconds: Int64 = 100
    /// 报告的去处;nil 时吞掉。
    public var report: (@Sendable (String) -> Void)?

    public init() {}
}
