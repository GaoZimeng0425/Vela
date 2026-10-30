/// 部分结果合并(纯逻辑,可单测)。原则:**宁可边界多一个字,不能丢字**。
///
/// 识别引擎对同一段音频先给易变(volatile)结果、再给定稿(final),两者区间起点未必相同
/// (真机:无字级时间的整句结果从 0s 起,逐字定稿从开口处 0.78s 起)。旧做法按起点分槽,
/// 两份并存,终稿把同一句拼两遍。现在的规则(对齐 Apple 示例「定稿追加、易变整体替换」):
/// - 定稿只追加;旧定稿仅在被新定稿**整体包含**时让位(同一段话的两份定稿),部分重叠两份都留;
/// - 易变结果整体替换上一份易变,再按**片段中点**去掉落在已定稿区间里的字——新词照留;
/// - 新定稿到来时,同样按片段中点清掉被它覆盖的易变字。
/// 区间或片段时间无效(NaN / 无穷)时按「接在已定稿之后」处理,不崩、不留下顶替不掉的条目。
struct TranscriptMerger {
    private struct Entry {
        let start: Double
        let end: Double
        let segments: [TranscriptSegment]

        func covers(_ time: Double) -> Bool { time >= start - TranscriptMerger.tolerance && time <= end + TranscriptMerger.tolerance }
    }

    /// 边界容差(秒):相邻两段边界的计时抖动
    static let tolerance = 0.05

    private var locked: [Entry] = []
    private var volatile: [TranscriptSegment] = []

    mutating func apply(_ segments: [TranscriptSegment], start: Double, end: Double, isFinal: Bool) {
        if isFinal {
            let lockedEnd = locked.map(\.end).max() ?? 0
            let s = start.isFinite ? start : lockedEnd
            let entry = Entry(start: s, end: end.isFinite ? max(s, end) : s, segments: segments)
            locked.removeAll { entry.start <= $0.start + Self.tolerance && $0.end - Self.tolerance <= entry.end }
            locked.append(entry)
            locked.sort { $0.start < $1.start }
            volatile.removeAll { segment in Self.midpoint(segment).map(entry.covers) ?? false }
        } else {
            volatile = segments.filter { segment in
                guard let mid = Self.midpoint(segment) else { return true }
                return !locked.contains { $0.covers(mid) }
            }
        }
    }

    /// 已定稿段按时间序展开,再接当前易变片段(易变总在最新、未定稿的那一段)。
    var segments: [TranscriptSegment] {
        locked.flatMap(\.segments) + volatile
    }

    var text: String { segments.map(\.text).joined() }

    private static func midpoint(_ segment: TranscriptSegment) -> Double? {
        let mid = (segment.start + segment.end) / 2
        return mid.isFinite ? mid : nil
    }
}
