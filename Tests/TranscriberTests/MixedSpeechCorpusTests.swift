import Testing
@testable import Transcriber

@Suite("中英混说语料")
struct MixedSpeechCorpusTests {
    private static let vocabulary = Set(EnglishVocabulary.all.flatMap(MixedTextMetric.tokens))

    private func sentences(_ group: MixedSpeechCorpus.Group) -> [MixedSpeechCorpus.Sentence] {
        MixedSpeechCorpus.sentences.filter { $0.group == group }
    }

    @Test("两组混合句和词表对得上:一组的英文词全在表里,另一组一个都不在")
    func mixedGroupsMatchVocabulary() {
        for sentence in sentences(.mixedInVocabulary) {
            let words = Set(sentence.englishRuns.flatMap(MixedTextMetric.tokens))
            #expect(!words.isEmpty && words.isSubset(of: Self.vocabulary), "\(sentence.id)")
        }
        for sentence in sentences(.mixedOutOfVocabulary) {
            let words = Set(sentence.englishRuns.flatMap(MixedTextMetric.tokens))
            #expect(!words.isEmpty && words.isDisjoint(with: Self.vocabulary), "\(sentence.id)")
        }
    }

    @Test("句数够:混合 60、纯中文 20、纯英文 20;编号不重")
    func corpusIsLargeEnough() {
        #expect(sentences(.mixedInVocabulary).count + sentences(.mixedOutOfVocabulary).count >= 60)
        #expect(sentences(.chinese).count >= 20)
        #expect(sentences(.english).count >= 20)
        #expect(Set(MixedSpeechCorpus.sentences.map(\.id)).count == MixedSpeechCorpus.sentences.count)
    }

    @Test("英文段切法:连着的词算一段,中文隔开的算两段,数字带单位算一段")
    func englishRuns() {
        func runs(_ text: String) -> [String] {
            MixedSpeechCorpus.Sentence(id: "", text: text, group: .chinese, wordClass: nil).englishRuns
        }
        #expect(runs("先 commit 再 push") == ["commit", "push"])
        #expect(runs("这个方案 make sense 吗") == ["make sense"])
        #expect(runs("内存涨到 16 GB 了") == ["16 GB"])
        #expect(runs("今天天气不错") == [])
    }

    @Test("英文词认对没有:不计大小写和词内空格,不认半个词")
    func hearsWord() {
        #expect(MixedSpeechReport.hears("SwiftUI", in: "把 swift UI的页面"))
        #expect(MixedSpeechReport.hears("API", in: "这个A P I 不对"))
        #expect(MixedSpeechReport.hears("16 GB", in: "涨到16GB了"))
        #expect(!MixedSpeechReport.hears("PR", in: "这个 product"))
        #expect(!MixedSpeechReport.hears("commit", in: "先靠米再说"))
    }

    @Test("汇总:错误率按组内总字词数算,错词按类别数")
    func reportCountsByGroupAndClass() {
        let sentence = MixedSpeechCorpus.Sentence(
            id: "x", text: "打开 Xcode 看一下", group: .mixedInVocabulary, wordClass: .product)
        let report = MixedSpeechReport(heard: [
            HeardSentence(sentence: sentence, text: "打开 Xcote看一下。"),
            HeardSentence(sentence: sentence, text: "打开Xcode看一下")
        ]).text
        // 参考 6 个字词(打 开 xcode 看 一 下),两遍共 12,错 1 → 8.3%
        #expect(report.contains("混合·词在表里:8.3%(逐句平均 8.3%,2 句)"))
        #expect(report.contains("常见产品名:2 句 2 词,错 1"))
    }
}
