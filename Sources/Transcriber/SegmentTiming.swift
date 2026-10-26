import CoreMedia
import Foundation
import Speech

/// 识别结果 → 带时间的片段(ADR-0019 第 6 条)。
///
/// 转写模块开了 `.audioTimeRange` 后,结果文本的每个 run 带自己的音频时间(中文实测一字一 run);
/// 一个 run 一个片段。没带时间的 run(标点、空白等)并进前一片段,打头的没有前一片段则先占结果
/// `range` 的起点。整条结果都没带时间时退回一个覆盖结果 `range` 的片段。
/// 保证:片段文本按序拼接 == 结果文本。
enum SegmentTiming {
    static func segments(of text: AttributedString, in range: CMTimeRange) -> [TranscriptSegment] {
        var pieces: [TranscriptSegment] = []
        var pending = ""  // 打头、还没有片段可并入的无时间文本
        for run in text.runs {
            let piece = String(text[run.range].characters)
            if let time = run.audioTimeRange {
                pieces.append(TranscriptSegment(
                    text: pending + piece, start: time.start.seconds, end: time.end.seconds))
                pending = ""
            } else if let last = pieces.last {
                pieces[pieces.count - 1] = TranscriptSegment(
                    text: last.text + piece, start: last.start, end: last.end)
            } else {
                pending += piece
            }
        }
        if pieces.isEmpty {
            let whole = String(text.characters)
            return whole.isEmpty
                ? []
                : [TranscriptSegment(text: whole, start: range.start.seconds, end: range.end.seconds)]
        }
        return pieces
    }
}
