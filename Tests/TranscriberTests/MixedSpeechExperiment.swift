import Foundation
import Testing
import TestTempRoot
import TestWaits
@testable import Transcriber

/// 中英混说:给不给识别器英文词表的对照实验(ADR-0005)。默认关,一次跑一个模块、一种语音(约 10 分钟):
///
///     VELA_ASR_EXPERIMENT=generic VELA_ASR_VOICE=Tingting VELA_ASR_OUT=<表格.tsv> swift test --filter MixedSpeechExperiment
///
/// 每句两边挨着跑、先后轮换(机器忙的时候两边一样慢);开头各热身两句不计。结果按「模块、语音、句子、哪一边」
/// 写进表格,重跑只覆盖同一格;每次跑完按表格里这个模块的全部语音出汇总。
///
/// 错误率 = 组内总编辑数 ÷ 组内总参考字词数(`MixedTextMetric` 口径),决定规则用这个数;
/// 另报逐句错误率的平均,和旧跑分可比。规则见 `VocabularyVerdict`,都在第一次跑分前定好。
@Suite(
    "中英混说对照实验",
    .enabled(if: ProcessInfo.processInfo.environment["VELA_ASR_EXPERIMENT"] != nil),
    .timeLimit(.minutes(24))
)
struct MixedSpeechExperiment {
    @Test("不给词表 与 给词表")
    func compare() async throws {
        let env = ProcessInfo.processInfo.environment
        let kind = try #require(TranscriberModuleKind(rawValue: env["VELA_ASR_EXPERIMENT"] ?? ""))
        let voice = env["VELA_ASR_VOICE"] ?? "Tingting"
        let table = env["VELA_ASR_OUT"].map { URL(fileURLWithPath: $0) }
            ?? TestTempRoot.url.appendingPathComponent("mixed-speech.tsv")

        var items: [(sentence: MixedSpeechCorpus.Sentence, item: BaselineCorpus.Item)] = []
        for sentence in MixedSpeechCorpus.sentences {
            let wav = try await SpokenSample.synthesize(sentence.text, voice: voice)
            items.append((sentence, BaselineCorpus.Item(id: sentence.id, wav: wav, reference: sentence.text)))
        }
        for (_, item) in items.prefix(2) {
            for variant in Variant.allCases { _ = try await measure(item, kind, variant) }
        }

        var rows = try ExperimentRow.load(table)
        for (index, (sentence, item)) in items.enumerated() {
            let order = index.isMultiple(of: 2) ? Variant.allCases : Variant.allCases.reversed()
            for variant in order {
                let result = try await measure(item, kind, variant)
                let row = ExperimentRow(
                    module: kind.rawValue, voice: voice, id: sentence.id, variant: variant,
                    firstMs: result.firstMs, finalMs: result.finalMs, text: result.text)
                rows.removeAll { $0.key == row.key }
                rows.append(row)
            }
        }
        try ExperimentRow.save(rows, to: table)
        print(ExperimentReport(rows: rows.filter { $0.module == kind.rawValue }).text)
    }

    private func measure(
        _ item: BaselineCorpus.Item, _ kind: TranscriberModuleKind, _ variant: Variant
    ) async throws -> (firstMs: Double?, finalMs: Double, text: String) {
        let words = variant == .vocabulary ? EnglishVocabulary.all : []
        let module = ASRBaselineRunner.Module(label: variant.rawValue) { wav in
            HybridTranscriber(
                engine: SpeechAnalyzerEngine(input: .wavFile(wav), module: kind, contextualStrings: words),
                finalizer: SystemFinalDraft())
        }
        let result = try await ASRBaselineRunner.measure(item, module: module, clock: ContinuousClock())
        return (result.firstMs, result.finalMs, result.text)
    }
}

enum Variant: String, CaseIterable, Sendable {
    case plain = "不给词表"
    case vocabulary = "给词表"
}

/// 用 `say` 合成一句,存进测试临时目录。
enum SpokenSample {
    struct Failed: Error { let text: String }

    static func synthesize(_ text: String, voice: String) async throws -> URL {
        let url = TestTempRoot.url.appendingPathComponent("spoken-\(UUID().uuidString).wav")
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-v", voice, "-o", url.path, "--data-format=LEI16@16000", text]
        try say.run()
        let exited = await TestWaits.until(within: .seconds(15)) { !say.isRunning }
        if !exited { say.terminate() }
        guard exited, say.terminationStatus == 0 else { throw Failed(text: text) }
        return url
    }
}
