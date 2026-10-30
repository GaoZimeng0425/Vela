/// 部分结果合并(纯逻辑,可单测)。
///
/// 识别引擎对同一段音频会先给易变(volatile)结果、再给定稿(final),两者的区间起点未必相同
/// (真机:无字级时间的整句结果从 0s 起,逐字定稿从开口处 0.78s 起)。按起点分槽会让两份并存、
/// 终稿把同一句拼两遍。这里按**时间区间重叠**判定「同一段」:
/// - 任何新结果都清掉与之重叠的易变结果;
/// - 定稿还顶替与之重叠的旧定稿(后到者为准);
/// - 易变结果若与已定稿的段重叠,丢弃(已定稿不被回退)。
/// 区间只在边界相接(容差内)不算重叠;零时长结果按起点相同算重叠。
struct TranscriptMerger {
    private struct Entry {
        let start: Double
        let end: Double
        let segments: [TranscriptSegment]
    }

    /// 重叠容差(秒):相邻两段边界的计时抖动不算重叠
    static let tolerance = 0.05

    private var locked: [Entry] = []
    private var volatile: [Entry] = []

    mutating func apply(_ segments: [TranscriptSegment], start: Double, end: Double, isFinal: Bool) {
        let entry = Entry(start: start, end: max(start, end), segments: segments)
        volatile.removeAll { Self.overlaps($0, entry) }
        if isFinal {
            locked.removeAll { Self.overlaps($0, entry) }
            locked.append(entry)
        } else if !locked.contains(where: { Self.overlaps($0, entry) }) {
            volatile.append(entry)
        }
    }

    /// 全部段(定稿与易变)按音频时间序排列的片段。
    var segments: [TranscriptSegment] {
        (locked + volatile).sorted { $0.start < $1.start }.flatMap(\.segments)
    }

    var text: String { segments.map(\.text).joined() }

    private static func overlaps(_ a: Entry, _ b: Entry) -> Bool {
        if a.start == b.start { return true }
        return max(a.start, b.start) < min(a.end, b.end) - tolerance
    }
}
