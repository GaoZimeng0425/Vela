import Testing
@testable import Transcriber

/// 部分结果合并:同一段音频的结果互相顶替(按时间区间重叠判定),不同段按时间序拼接。
@Suite("TranscriptMerger", .timeLimit(.minutes(5)))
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

    @Test("定稿整体包含旧定稿:旧的让位(同一段话的两份定稿不重复)")
    func containingFinalReplacesContainedFinal() {
        var merger = TranscriptMerger()
        merger.apply(Self.chars("我的任心。", from: 0.5), start: 0.5, end: 2.0, isFinal: true)
        merger.apply([TranscriptSegment(text: "我的任务。", start: 0, end: 2.0)], start: 0, end: 2.0, isFinal: true)
        #expect(merger.text == "我的任务。")
    }

    @Test("反例:两份定稿只部分重叠——两份都留,不丢前半句")
    func partiallyOverlappingFinalsBothKept() {
        var merger = TranscriptMerger()
        merger.apply(Self.chars("今天天气很好", from: 0, step: 0.3), start: 0, end: 1.8, isFinal: true)
        merger.apply(Self.chars("我们出去玩", from: 1.6, step: 0.3), start: 1.6, end: 3.1, isFinal: true)
        #expect(merger.text == "今天天气很好我们出去玩")
    }

    @Test("反例:易变结果起点落在定稿区间内但带着新词——只去掉落在定稿里的字,新词保留")
    func volatileStraddlingLockedKeepsNewWords() {
        var merger = TranscriptMerger()
        merger.apply(Self.chars("打开微信", from: 0, step: 0.25), start: 0, end: 1.0, isFinal: true)
        let tail = [TranscriptSegment(text: "信", start: 0.9, end: 1.0)] + Self.chars("然后发消息", from: 1.0, step: 0.22)
        merger.apply(tail, start: 0.9, end: 2.1, isFinal: false)
        #expect(merger.text == "打开微信然后发消息")
    }

    @Test("反例:前面已有一块定稿,再来一条从 0 起的整句易变——不丢、不重复前面的定稿(整句易变在定稿出来前只作实时显示)")
    func wholeSentenceVolatileAfterPartialFinal() {
        var merger = TranscriptMerger()
        merger.apply(Self.chars("我现在", from: 0.78, step: 0.3), start: 0.78, end: 1.7, isFinal: true)
        merger.apply([TranscriptSegment(text: "我现在都不用我去了。", start: 0, end: 4.0)], start: 0, end: 4.0, isFinal: false)
        // 整句片段中点 2.0s 不在已定稿 0.78–1.7 内:实时显示两份并存(宁重复不丢字),定稿到来后收敛
        #expect(merger.text.contains("我现在都不用我去了。"))
        merger.apply(Self.chars("都不用我去了。", from: 1.7, step: 0.33), start: 1.7, end: 4.0, isFinal: true)
        #expect(merger.text == "我现在都不用我去了。")
    }

    @Test("区间时间无效(NaN / 无穷):不崩、按起点相接处理,不留下永远顶替不掉的条目")
    func invalidRangesHandled() {
        var merger = TranscriptMerger()
        merger.apply([TranscriptSegment(text: "甲", start: .nan, end: .nan)], start: .nan, end: .nan, isFinal: false)
        merger.apply([TranscriptSegment(text: "乙", start: .nan, end: .nan)], start: .nan, end: .nan, isFinal: false)
        #expect(merger.text == "乙")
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

    @Test("两份都是定稿:先到无字级时间的整句(0–4s)、后到逐字(0.78–4s)——只留一份;反过来到达也只留一份")
    func twoFinalsSameSentenceEitherOrder() {
        let sentence = "我现在都不用我去了。"
        var a = TranscriptMerger()
        a.apply([TranscriptSegment(text: sentence, start: 0, end: 4.0)], start: 0, end: 4.0, isFinal: true)
        a.apply(Self.chars(sentence, from: 0.78, step: 0.32), start: 0.78, end: 4.0, isFinal: true)
        #expect(a.text == sentence)
        var b = TranscriptMerger()
        b.apply(Self.chars(sentence, from: 0.78, step: 0.32), start: 0.78, end: 4.0, isFinal: true)
        b.apply([TranscriptSegment(text: sentence, start: 0, end: 4.0)], start: 0, end: 4.0, isFinal: true)
        #expect(b.text == sentence)
    }

    @Test("紧贴定稿末尾的短字(计时抖动落在边界外一点)不被当成已定稿删掉")
    func shortWordJustAfterLockedKept() {
        var merger = TranscriptMerger()
        merger.apply(Self.chars("打开微信", from: 0, step: 0.25), start: 0, end: 1.0, isFinal: true)
        let tail = [TranscriptSegment(text: "了", start: 0.98, end: 1.06), TranscriptSegment(text: "吧", start: 1.06, end: 1.3)]
        merger.apply(tail, start: 0.98, end: 1.3, isFinal: false)
        #expect(merger.text == "打开微信了吧")
    }

    @Test("易变的字落在两块定稿之间的空隙里:按时间序输出,不排到后面")
    func volatileInGapStaysInOrder() {
        var merger = TranscriptMerger()
        merger.apply(Self.chars("甲乙", from: 0, step: 0.3), start: 0, end: 0.6, isFinal: true)
        merger.apply(Self.chars("丙丁", from: 2.0, step: 0.3), start: 2.0, end: 2.6, isFinal: true)
        merger.apply([TranscriptSegment(text: "中", start: 1.0, end: 1.3)], start: 1.0, end: 1.3, isFinal: false)
        #expect(merger.text == "甲乙中丙丁")
    }

    @Test("反例 E:两份定稿部分重叠都保留时,各自整段输出,不逐字交错")
    func partialOverlapKeepsBlocksIntact() {
        var merger = TranscriptMerger()
        merger.apply(Self.chars("今天天气很好", from: 0, step: 0.3), start: 0, end: 1.8, isFinal: true)
        merger.apply(Self.chars("我们出去玩", from: 1.2, step: 0.3), start: 1.2, end: 2.7, isFinal: true)
        #expect(merger.text == "今天天气很好我们出去玩")
    }

    @Test("反例 F:新定稿不带字级时间、区间从 0 起但只有新说的话(字更少)——前句不丢")
    func wideUntimedFinalDoesNotSwallowEarlier() {
        var merger = TranscriptMerger()
        merger.apply(Self.chars("今天天气很好", from: 0, step: 0.3), start: 0, end: 1.8, isFinal: true)
        merger.apply([TranscriptSegment(text: "我们出去玩", start: 0, end: 3.1)], start: 0, end: 3.1, isFinal: true)
        #expect(merger.text.contains("今天天气很好") && merger.text.contains("我们出去玩"))
    }

    @Test("反例 G:新定稿带字级时间但结果区间从 0 起——按字的实际时间判定,前句不丢")
    func wideTimedFinalUsesCharacterSpan() {
        var merger = TranscriptMerger()
        merger.apply(Self.chars("今天天气很好", from: 0, step: 0.3), start: 0, end: 1.8, isFinal: true)
        merger.apply(Self.chars("我们出去玩", from: 1.8, step: 0.26), start: 0, end: 3.1, isFinal: true)
        #expect(merger.text == "今天天气很好我们出去玩")
    }

    @Test("反例 H:同一份定稿内两个字时间重叠——保持识别给出的字序")
    func innerOrderPreserved() {
        var merger = TranscriptMerger()
        let segs = [TranscriptSegment(text: "十二", start: 0, end: 1.0), TranscriptSegment(text: "点半", start: 0.2, end: 0.6)]
        merger.apply(segs, start: 0, end: 1.0, isFinal: true)
        #expect(merger.text == "十二点半")
    }
}
