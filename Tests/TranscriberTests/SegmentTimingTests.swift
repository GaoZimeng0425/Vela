import CoreMedia
import Foundation
import Speech
import Testing
@testable import Transcriber

/// 识别结果 → 字级片段(ADR-0019 第 6 条)。
struct SegmentTimingTests {
    private func run(_ text: String, _ start: Double, _ end: Double) -> AttributedString {
        var piece = AttributedString(text)
        piece.audioTimeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 1_000),
            end: CMTime(seconds: end, preferredTimescale: 1_000))
        return piece
    }

    private let resultRange = CMTimeRange(
        start: CMTime(seconds: 0, preferredTimescale: 1_000), end: CMTime(seconds: 3, preferredTimescale: 1_000))

    @Test("带时间的 run 一个一段,时间原样取")
    func timedRunsBecomeSegments() {
        let text = run("把", 0, 0.24) + run("这", 0.24, 0.36)
        #expect(SegmentTiming.segments(of: text, in: resultRange) == [
            TranscriptSegment(text: "把", start: 0, end: 0.24),
            TranscriptSegment(text: "这", start: 0.24, end: 0.36),
        ])
    }

    @Test("无时间的 run 并进前一段;打头的并进第一个带时间的段")
    func untimedRunsMerge() {
        let text = AttributedString("「") + run("删", 0.5, 0.7) + AttributedString(",") + run("掉", 0.9, 1.1)
        let segments = SegmentTiming.segments(of: text, in: resultRange)
        #expect(segments == [
            TranscriptSegment(text: "「删,", start: 0.5, end: 0.7),
            TranscriptSegment(text: "掉", start: 0.9, end: 1.1),
        ])
        #expect(segments.map(\.text).joined() == String(text.characters))
    }

    @Test("整条都没时间:退回一个覆盖结果 range 的段;空文本无段")
    func fallsBackToResultRange() {
        #expect(SegmentTiming.segments(of: AttributedString("打开备忘录"), in: resultRange) == [
            TranscriptSegment(text: "打开备忘录", start: 0, end: 3)
        ])
        #expect(SegmentTiming.segments(of: AttributedString(""), in: resultRange).isEmpty)
    }
}
