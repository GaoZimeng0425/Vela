import Foundation
import Testing
import TestTempRoot
import TestWaits
@testable import Transcriber

/// 中英混说跑分(ADR-0005「中英混说」一节):按组、按英文词的类别看识别错在哪。默认关;一个模块一种语音十来分钟,几组并行:
///
///     VELA_ASR_MIXED=generic,dictation swift test --filter MixedSpeechBenchmark
///
/// 句子见 `MixedSpeechCorpus`,`say` 现合成进测试临时目录;合成语音不是真人,数字只用来比较。
/// 换识别内核时在 `ASRBaselineRunner.Module` 换一个实现就能量。
///
/// 错误率 = 组内总编辑数 ÷ 组内总参考字词数(`MixedTextMetric` 口径);另报逐句错误率的平均,和 `asr-baseline` 可比。
@Suite("中英混说跑分", .enabled(if: !BenchmarkSetup.modules.isEmpty), .timeLimit(.minutes(24)))
struct MixedSpeechBenchmark {
    @Test("各组错误率与各类英文词错词数", arguments: BenchmarkSetup.modules, BenchmarkSetup.voices)
    func measure(kind: TranscriberModuleKind, voice: String) async throws {
        let module = ASRBaselineRunner.Module(label: kind.rawValue) { wav in
            HybridTranscriber(engine: SpeechAnalyzerEngine(input: .wavFile(wav), module: kind), finalizer: SystemFinalDraft())
        }
        var heard: [HeardSentence] = []
        for sentence in MixedSpeechCorpus.sentences {
            let wav = try await synthesize(sentence.text, voice: voice)
            let item = BaselineCorpus.Item(id: sentence.id, wav: wav, reference: sentence.text)
            let result = try await ASRBaselineRunner.measure(item, module: module, clock: ContinuousClock())
            heard.append(HeardSentence(sentence: sentence, text: result.text))
            print("[\(kind.rawValue) \(voice)] \(sentence.id) \(String(format: "%.0fms", result.finalMs)) \(sentence.text) → \(result.text)")
        }
        print("== \(kind.rawValue) \(voice) ==\n\(MixedSpeechReport(heard: heard).text)")
    }

    private func synthesize(_ text: String, voice: String) async throws -> URL {
        let url = TestTempRoot.url.appendingPathComponent("spoken-\(UUID().uuidString).wav")
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-v", voice, "-o", url.path, "--data-format=LEI16@16000", text]
        try say.run()
        let exited = await TestWaits.until(within: .seconds(15)) { !say.isRunning }
        if !exited { say.terminate() }
        try #require(exited && say.terminationStatus == 0, "say 没合成出来:\(text)")
        return url
    }
}

/// 跑哪几组,从环境变量读。
enum BenchmarkSetup {
    private static let env = ProcessInfo.processInfo.environment
    static let modules = (env["VELA_ASR_MIXED"] ?? "").split(separator: ",").compactMap { TranscriberModuleKind(rawValue: String($0)) }
    static let voices = (env["VELA_ASR_VOICE"] ?? "Tingting,Meijia").split(separator: ",").map(String.init)
}

struct HeardSentence {
    let sentence: MixedSpeechCorpus.Sentence
    let text: String
}

struct MixedSpeechReport {
    let heard: [HeardSentence]

    var text: String {
        let groups = MixedSpeechCorpus.Group.allCases.map { group in
            let picked = heard.filter { $0.sentence.group == group }
            return "\(group.rawValue):\(percent(pooledRate(picked)))(逐句平均 \(percent(meanRate(picked))),\(picked.count) 句)"
        }
        let classes = MixedSpeechCorpus.WordClass.allCases.map { wordClass in
            let picked = heard.filter { $0.sentence.wordClass == wordClass }
            let words = picked.flatMap { heard in heard.sentence.englishRuns.map { (word: $0, text: heard.text) } }
            return "\(wordClass.rawValue):\(picked.count) 句 \(words.count) 词,错 \(words.count { !Self.hears($0.word, in: $0.text) })"
        }
        return (groups + classes).joined(separator: "\n")
    }

    /// 英文词认对没有:不计大小写、标点和词内空格(「Swift UI」算认对 SwiftUI),但不认半个词(product 不算 PR)。
    static func hears(_ word: String, in text: String) -> Bool {
        let target = MixedTextMetric.tokens(word).joined()
        let tokens = MixedTextMetric.tokens(text)
        return tokens.indices.contains { start in
            var joined = ""
            for token in tokens[start...] {
                joined += token
                if joined == target { return true }
                if joined.count >= target.count { return false }
            }
            return false
        }
    }

    private func counts(_ heard: HeardSentence) -> (edits: Int, tokens: Int) {
        let reference = MixedTextMetric.tokens(heard.sentence.text)
        return (MixedTextMetric.levenshtein(MixedTextMetric.tokens(heard.text), reference), reference.count)
    }

    private func pooledRate(_ heard: [HeardSentence]) -> Double {
        let all = heard.map(counts)
        return Double(all.map(\.edits).reduce(0, +)) / Double(all.map(\.tokens).reduce(0, +))
    }

    private func meanRate(_ heard: [HeardSentence]) -> Double {
        heard.map { Double(counts($0).edits) / Double(counts($0).tokens) }.reduce(0, +) / Double(heard.count)
    }

    private func percent(_ value: Double) -> String { String(format: "%.1f%%", value * 100) }
}
