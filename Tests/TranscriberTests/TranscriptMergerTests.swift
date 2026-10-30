import Testing
@testable import Transcriber

/// 部分结果合并:同一段音频的结果互相顶替(按时间区间重叠判定),不同段按时间序拼接。
@Suite("TranscriptMerger")
struct TranscriptMergerTests {
    private static func chars(_ text: String, from start: Double, step: Double = 0.3) -> [TranscriptSegment] {
        text.enumerated().map { i, c in
            TranscriptSegment(text: String(c), start: start + Double(i) * step, end: start + Double(i + 1) * step)
        }
    }

    @Test("真机复现:整句结果(0–4s,无字级时间)与逐字定稿(0.78–4s)是同一段话,不能拼成两遍")
    func wholeSentenceAndCharFinalDoNotDuplicate() {
        var merger = TranscriptMerger()
        let sentence = "我现在都不用我去了。"
        merger.apply([TranscriptSegment(text: sentence, start: 0, end: 4.0)], start: 0, end: 4.0, isFinal: false)
        merger.apply(Self.chars(sentence, from: 0.78, step: 0.32), start: 0.78, end: 4.0, isFinal: true)
        #expect(merger.text == sentence)
    }

    @Test("两份定稿覆盖同一段音频:后到的顶替先到的(无论谁带字级时间)")
    func laterFinalSupersedesOverlappingFinal() {
        var merger = TranscriptMerger()
        merger.apply(Self.chars("我的任心。", from: 0.5), start: 0.5, end: 2.0, isFinal: true)
        merger.apply([TranscriptSegment(text: "我的任务。", start: 0, end: 2.0)], start: 0, end: 2.0, isFinal: true)
        #expect(merger.text == "我的任务。")
    }

    @Test("前后两句不重叠:按时间序拼接;只在边界相接不算重叠")
    func adjacentSentencesConcatenate() {
        var merger = TranscriptMerger()
        merger.apply(Self.chars("打开微信", from: 0, step: 0.25), start: 0, end: 1.0, isFinal: true)
        merger.apply(Self.chars("然后发消息", from: 1.0, step: 0.2), start: 1.0, end: 2.0, isFinal: true)
        #expect(merger.text == "打开微信然后发消息")
    }

    @Test("易变结果:同段内不断改写只留最新;已定稿的段不被晚到的易变结果回退")
    func volatileReplacedAndNeverRegressesLocked() {
        var merger = TranscriptMerger()
        merger.apply([TranscriptSegment(text: "打开", start: 0, end: 0.5)], start: 0, end: 0.5, isFinal: false)
        merger.apply([TranscriptSegment(text: "打开微", start: 0, end: 0.8)], start: 0, end: 0.8, isFinal: false)
        #expect(merger.text == "打开微")
        merger.apply(Self.chars("打开微信", from: 0, step: 0.25), start: 0, end: 1.0, isFinal: true)
        merger.apply([TranscriptSegment(text: "大开", start: 0.1, end: 0.6)], start: 0.1, end: 0.6, isFinal: false)
        #expect(merger.text == "打开微信")
        merger.apply([TranscriptSegment(text: "然后", start: 1.0, end: 1.4)], start: 1.0, end: 1.4, isFinal: false)
        #expect(merger.text == "打开微信然后")
    }

    @Test("零时长结果:与同起点的结果互相顶替(保持原按起点分槽的语义)")
    func zeroLengthSameStartReplaces() {
        var merger = TranscriptMerger()
        merger.apply([TranscriptSegment(text: "嗯", start: 1.0, end: 1.0)], start: 1.0, end: 1.0, isFinal: false)
        merger.apply([TranscriptSegment(text: "嗯好", start: 1.0, end: 1.0)], start: 1.0, end: 1.0, isFinal: false)
        #expect(merger.text == "嗯好")
    }

    @Test("片段按时间序输出,拼接 == 文本")
    func segmentsMatchText() {
        var merger = TranscriptMerger()
        merger.apply(Self.chars("然后", from: 2.0), start: 2.0, end: 2.6, isFinal: true)
        merger.apply(Self.chars("先", from: 0), start: 0, end: 0.3, isFinal: true)
        #expect(merger.segments.map(\.text).joined() == merger.text)
        #expect(merger.text == "先然后")
    }
}
