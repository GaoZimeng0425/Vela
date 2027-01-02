import Foundation
import Transcriber

/// 一句话里各个词是什么时候说的:片段时间以录音第一个采样为原点,`startedAt` 是那个采样的系统开机时刻
/// (与 `PointingInput.at` 同一只钟),两边由此换到一条时间轴上
public struct SpeechTiming: Sendable, Equatable {
    public let segments: [TranscriptSegment]
    public let startedAt: Double

    public init(segments: [TranscriptSegment], startedAt: Double) {
        self.segments = segments
        self.startedAt = startedAt
    }
}

/// 子句级对齐(ADR-0019 第 5 条):一句话里指了几处时,在原话里标出每一处是说到哪儿时指的。
/// 规则照 Scrawl(调研 §十七):子句在标点或长停顿处断;指的那一刻子句开始不超过 3 秒就标在句头,
/// 否则离句尾不到 1.2 秒标在句尾,再否则仍标句头——任何情况都不把一个子句切成两半
public enum PointingAlignment {
    static let headWindow = 3.0
    static let tailWindow = 1.2
    static let pause = 1.5
    static let punctuation = Set<Character>(",。?!;、,.?!;")

    private struct Clause {
        var text: String
        var start: Double
        var end: Double
    }

    /// 返回插好「〔指N〕」的原话(N = 这句话里第几处,从 1 起)。只指了一处、哪一处没记时刻、
    /// 或片段拼起来对不上原话(终稿改过字)时返回 nil:宁可不标,不标错
    public static func mark(transcript: String, pointedAt: [Double?], timing: SpeechTiming) -> String? {
        let times = pointedAt.compactMap { $0 }
        guard pointedAt.count > 1, times.count == pointedAt.count else { return nil }
        let joined = timing.segments.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        let clauses = clauses(of: timing.segments)
        guard joined == transcript, !clauses.isEmpty else { return nil }
        var heads = [String](repeating: "", count: clauses.count)
        var tails = heads
        for (index, time) in times.enumerated() {
            let spoken = time - timing.startedAt
            let clause = nearest(to: spoken, in: clauses)
            let mark = "〔指\(index + 1)〕"
            let atTail = spoken - clauses[clause].start > headWindow && clauses[clause].end - spoken <= tailWindow
            if atTail { tails[clause] += mark } else { heads[clause] += mark }
        }
        return clauses.indices.map { heads[$0] + clauses[$0].text + tails[$0] }.joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func clauses(of segments: [TranscriptSegment]) -> [Clause] {
        var result: [Clause] = []
        var closed = true
        for segment in segments {
            if !closed, let last = result.last, segment.start - last.end < pause {
                result[result.count - 1] = Clause(text: last.text + segment.text, start: last.start, end: segment.end)
            } else {
                result.append(Clause(text: segment.text, start: segment.start, end: segment.end))
            }
            closed = segment.text.trimmingCharacters(in: .whitespaces).last.map(punctuation.contains) ?? false
        }
        return result
    }

    /// 时间上最近的子句(落在里面距离是 0;停顿里取近的一头,一样近取后一句)
    private static func nearest(to time: Double, in clauses: [Clause]) -> Int {
        func distance(_ clause: Clause) -> Double { max(clause.start - time, time - clause.end, 0) }
        return clauses.indices.reversed().min { distance(clauses[$0]) < distance(clauses[$1]) } ?? 0
    }
}
