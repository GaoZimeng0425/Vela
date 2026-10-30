/// 部分结果合并(纯逻辑,可单测)。原则:**宁可边界多一个字,不能丢字**。
///
/// 识别引擎对同一段音频先给易变(volatile)结果、再给定稿(final),两者区间起点未必相同
/// (真机:无字级时间的整句结果从 0s 起,逐字定稿从开口处 0.78s 起)。旧做法按起点分槽,
/// 两份并存,终稿把同一句拼两遍。现在的规则(对齐 Apple 示例「定稿追加、易变整体替换」):
/// - 定稿只追加;旧定稿仅在**每个字的时间中点都落在新定稿区间里**时让位(同一段话的两份定稿,
///   无论谁带字级时间、谁先到),部分重叠两份都留;
/// - 易变结果整体替换上一份易变,再按**片段中点**去掉落在已定稿区间里的字——新词照留;
/// - 新定稿到来时,同样按片段中点清掉被它覆盖的易变字。
/// 区间或片段时间无效(NaN / 无穷)时按「接在已定稿之后」处理,不崩、不留下顶替不掉的条目。
struct TranscriptMerger {
    private struct Entry {
        let start: Double
        let end: Double
        let segments: [TranscriptSegment]

        /// 按中点判定,不加容差:紧贴边界的短字(了、吧)中点常在边界外一点点,加容差会误删
        func covers(_ time: Double) -> Bool { time >= start && time <= end }
    }

    private var locked: [Entry] = []
    private var volatile: [TranscriptSegment] = []

    mutating func apply(_ segments: [TranscriptSegment], start: Double, end: Double, isFinal: Bool) {
        if isFinal {
            let lockedEnd = locked.map(\.end).max() ?? 0
            let s = start.isFinite ? start : lockedEnd
            let entry = Entry(start: s, end: end.isFinite ? max(s, end) : s, segments: segments)
            locked.removeAll { old in
                let mids = old.segments.compactMap(Self.midpoint)
                return !mids.isEmpty && mids.allSatisfy(entry.covers)  // 无有效中点的旧定稿不让位(宁重勿丢)
            }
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

    /// 定稿与易变的字一起按时间(中点)排序;时间无效的保持原相对次序排在最后。
    var segments: [TranscriptSegment] {
        (locked.flatMap(\.segments) + volatile).enumerated()
            .sorted { lhs, rhs in
                let l = Self.midpoint(lhs.element) ?? .infinity, r = Self.midpoint(rhs.element) ?? .infinity
                return l == r ? lhs.offset < rhs.offset : l < r
            }
            .map(\.element)
    }

    var text: String { segments.map(\.text).joined() }

    private static func midpoint(_ segment: TranscriptSegment) -> Double? {
        let mid = (segment.start + segment.end) / 2
        return mid.isFinite ? mid : nil
    }
}
