import Foundation

/// 部分结果合并(纯逻辑,可单测)。原则:**宁可重复,不能丢字;不能把字序打乱**。
///
/// 识别引擎对同一段音频先给易变(volatile)结果、再给定稿(final),两者区间起点未必相同
/// (真机:无字级时间的整句结果从 0s 起,逐字定稿从开口处 0.78s 起)。旧做法按起点分槽,
/// 两份并存,终稿把同一句拼两遍。现在的规则(对齐 Apple 示例「定稿追加、易变整体替换」):
/// - 每份结果先算**实际覆盖时间**:带字级时间的取字的起止(结果区间常比文字宽,如从 0s 起);
///   不带的只能用结果区间。
/// - 定稿只追加;旧定稿仅在「每个字的中点都落在新定稿的实际覆盖时间里」**且**新定稿字数不少于它
///   (去掉标点空白)时让位——同一段话的两份定稿只留一份,区间虚宽但只含新话的定稿吞不掉前句;
///   不满足就两份都留(重复好过丢字)。
/// - 易变结果整体替换上一份易变,再按片段中点去掉落在已定稿覆盖时间里的字——新词照留;
///   新定稿到来时同样清掉被它覆盖的易变字。中点判定不加容差:紧贴边界的短字(了、吧)常在边界外一点点。
/// - 输出以「整份」为单位按时间排序(每份按首个有效中点),份内保持识别给出的字序。
/// - 时间无效(NaN / 无穷)的按「接在已定稿之后」处理,不崩、不留下顶替不掉的条目。
struct TranscriptMerger {
    private struct Block {
        let segments: [TranscriptSegment]
        /// 实际覆盖时间(带字级时间取字的起止,否则取结果区间)
        let start: Double
        let end: Double

        init(segments: [TranscriptSegment], start: Double, end: Double) {
            self.segments = segments
            let timed = segments.count > 1 || segments.first.map { $0.start != start || $0.end != end } ?? false
            let times = segments.flatMap { [$0.start, $0.end] }.filter(\.isFinite)
            if timed, let lo = times.min(), let hi = times.max() {
                self.start = lo
                self.end = hi
            } else {
                self.start = start
                self.end = max(start, end)
            }
        }

        func covers(_ time: Double) -> Bool { time >= start && time <= end }

        /// 排序键:首个有效中点(没有则排最后)
        var key: Double { segments.lazy.compactMap(TranscriptMerger.midpoint).first ?? .infinity }

        /// 内容字数(去掉标点与空白)
        var weight: Int { segments.reduce(0) { $0 + $1.text.unicodeScalars.filter(CharacterSet.alphanumerics.contains).count } }
    }

    private var locked: [Block] = []
    private var volatile: [TranscriptSegment] = []

    mutating func apply(_ segments: [TranscriptSegment], start: Double, end: Double, isFinal: Bool) {
        if isFinal {
            let lockedEnd = locked.map(\.end).max() ?? 0
            let s = start.isFinite ? start : lockedEnd
            let block = Block(segments: segments, start: s, end: end.isFinite ? max(s, end) : s)
            locked.removeAll { old in
                let mids = old.segments.compactMap(Self.midpoint)
                return !mids.isEmpty && mids.allSatisfy(block.covers) && block.weight >= old.weight
            }
            locked.append(block)
            volatile.removeAll { segment in Self.midpoint(segment).map(block.covers) ?? false }
        } else {
            volatile = segments.filter { segment in
                guard let mid = Self.midpoint(segment) else { return true }
                return !locked.contains { $0.covers(mid) }
            }
        }
    }

    /// 已定稿各份与当前易变按整份排序后展开(稳定:同键保持到达次序)。
    var segments: [TranscriptSegment] {
        let current = volatile.isEmpty ? [] : [Block(segments: volatile, start: .nan, end: .nan)]
        return (locked + current).enumerated()
            .sorted { lhs, rhs in
                lhs.element.key == rhs.element.key ? lhs.offset < rhs.offset : lhs.element.key < rhs.element.key
            }
            .flatMap(\.element.segments)
    }

    var text: String { segments.map(\.text).joined() }

    static func midpoint(_ segment: TranscriptSegment) -> Double? {
        let mid = (segment.start + segment.end) / 2
        return mid.isFinite ? mid : nil
    }
}
