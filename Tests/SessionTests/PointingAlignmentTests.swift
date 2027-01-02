import Foundation
import ScreenContext
import Testing
import Transcriber
@testable import Session

@Suite("指点的子句级对齐")
struct PointingAlignmentTests {
    /// 「把这个删掉,」0–2 秒、「放到那里」2.2–4 秒;录音在开机第 100 秒开始
    private let timing = SpeechTiming(
        segments: [TranscriptSegment(text: "把这个删掉,", start: 0, end: 2),
                   TranscriptSegment(text: "放到", start: 2.2, end: 3),
                   TranscriptSegment(text: "那里", start: 3, end: 4)],
        startedAt: 100)

    @Test func marksEachPointingAtItsClause() {
        let marked = PointingAlignment.mark(transcript: "把这个删掉,放到那里", pointedAt: [101, 103.5], timing: timing)
        #expect(marked == "〔指1〕把这个删掉,〔指2〕放到那里")
    }

    /// 长子句说到快完才指:标在句尾
    @Test func marksTailOfLongClause() {
        let long = SpeechTiming(segments: [TranscriptSegment(text: "把左边这一栏整个挪到那里", start: 0, end: 6)], startedAt: 0)
        let marked = PointingAlignment.mark(transcript: "把左边这一栏整个挪到那里", pointedAt: [1, 5.5], timing: long)
        #expect(marked == "〔指1〕把左边这一栏整个挪到那里〔指2〕")
    }

    @Test func leavesTextAloneWhenItCannotAlign() {
        // 只指一处、没记时刻、终稿与片段对不上
        #expect(PointingAlignment.mark(transcript: "把这个删掉,放到那里", pointedAt: [101], timing: timing) == nil)
        #expect(PointingAlignment.mark(transcript: "把这个删掉,放到那里", pointedAt: [101, nil], timing: timing) == nil)
        #expect(PointingAlignment.mark(transcript: "改过的终稿", pointedAt: [101, 103], timing: timing) == nil)
    }

    /// 箭头两端都进「用户指了」,编号两个都算进这句话带的 ref
    @Test func arrowListsBothEnds() {
        let arrow = PointingInput(
            tool: .arrow, point: .zero, target: PointedElement(ref: "e1", role: "AXButton", label: "草稿", appName: "备忘录"),
            destination: PointingDestination(point: CGPoint(x: 30, y: 40), target: nil))
        let text = PointingMessage.render(transcript: "挪过去", pointed: [arrow])
        #expect(text.contains("- 从 [e1] button「草稿」 到 没认出元素 @(30,40)(箭头)"))
        #expect(arrow.refs == ["e1"])
    }
}
