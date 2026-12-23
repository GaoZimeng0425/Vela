import AVFoundation
import Foundation
import Testing
import TestTempRoot
@testable import Transcriber

@Suite("英文词表", .timeLimit(.minutes(1)))
struct EnglishVocabularyTests {
    @Test("词表非空、不分大小写也没有重复、不超过系统上限 100 条")
    func vocabularyIsCleanAndWithinLimit() {
        let keys = EnglishVocabulary.all.map { $0.lowercased() }
        #expect(!keys.isEmpty)
        #expect(Set(keys).count == keys.count)
        #expect(keys.count <= 100)
    }

    @Test("词表真的到了识别器手里:文件与流式两种输入", arguments: [true, false])
    func vocabularyReachesRecognizer(fromFile: Bool) async throws {
        let input: SpeechAnalyzerEngine.Input = if fromFile {
            .wavFile(try Self.silentWav())
        } else {
            .synthesizedPCM(samples: [Float](repeating: 0.01, count: 8_000), sampleRate: 16_000)
        }
        let engine = SpeechAnalyzerEngine(input: input, contextualStrings: ["SwiftUI", "Docker"])
        do {
            _ = try await engine.beginSession()
        } catch TranscriberError.localeUnsupported {
            return // 本机没装 zh-CN 语音资产
        }
        #expect(await engine.activeContextualStrings == ["SwiftUI", "Docker"])
        _ = await engine.endSession()
    }

    private static func silentWav() throws -> URL {
        let url = TestTempRoot.url.appendingPathComponent("silent-\(UUID().uuidString).wav")
        let format = PCM.canonicalFormat()
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = try #require(PCM.buffer(from: [Float](repeating: 0, count: 8_000), format: format))
        try file.write(from: buffer)
        return url
    }
}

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
}
