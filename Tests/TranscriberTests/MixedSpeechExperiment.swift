import Foundation
import Testing
import TestTempRoot
import TestWaits
@testable import Transcriber

/// 中英混说:给不给识别器英文词表的对照实验(ADR-0005)。默认关;一个模块一种语音约 15 分钟,几组并行:
///
///     VELA_ASR_EXPERIMENT=generic,dictation VELA_ASR_OUT=<放表格的目录> swift test --filter MixedSpeechExperiment
///
/// 每句两边挨着跑、先后轮换(机器忙的时候两边一样慢);开头各热身两句不计。一个模块一种语音写一份表格,
/// 每量完一句就存,中途被停掉再跑一次就从没量过的那句接着来(要重量就删掉表格)。
/// 每组跑完按这个模块已有的全部表格出汇总。
///
/// 错误率 = 组内总编辑数 ÷ 组内总参考字词数(`MixedTextMetric` 口径),决定规则用这个数;
/// 另报逐句错误率的平均,和旧跑分可比。规则见 `VocabularyVerdict`,都在第一次跑分前定好。
@Suite(
    "中英混说对照实验",
    .enabled(if: !ExperimentSetup.modules.isEmpty),
    .timeLimit(.minutes(24))
)
struct MixedSpeechExperiment {
    @Test("不给词表 与 给词表", arguments: ExperimentSetup.modules, ExperimentSetup.voices)
    func compare(kind: TranscriberModuleKind, voice: String) async throws {
        let table = ExperimentSetup.folder.appendingPathComponent("\(kind.rawValue)-\(voice).tsv")

        for sentence in MixedSpeechCorpus.sentences.prefix(2) {
            let item = try await spoken(sentence, voice)
            for variant in Variant.allCases { _ = try await measure(item, kind, variant) }
        }

        var rows = try ExperimentRow.load(table)
        let done = Set(rows.map(\.id))
        for (index, sentence) in MixedSpeechCorpus.sentences.enumerated() where !done.contains(sentence.id) {
            let item = try await spoken(sentence, voice)
            for variant in index.isMultiple(of: 2) ? Variant.allCases : Variant.allCases.reversed() {
                let result = try await measure(item, kind, variant)
                rows.append(ExperimentRow(
                    module: kind.rawValue, voice: voice, id: sentence.id, variant: variant,
                    firstMs: result.firstMs, finalMs: result.finalMs, text: result.text))
            }
            try ExperimentRow.save(rows, to: table)
        }
        let finished = try ExperimentSetup.voices.flatMap {
            try ExperimentRow.load(ExperimentSetup.folder.appendingPathComponent("\(kind.rawValue)-\($0).tsv"))
        }
        print("== 模块 \(kind.rawValue) ==\n\(ExperimentReport(rows: finished).text)")
    }

    private func spoken(_ sentence: MixedSpeechCorpus.Sentence, _ voice: String) async throws -> BaselineCorpus.Item {
        BaselineCorpus.Item(
            id: sentence.id, wav: try await SpokenSample.synthesize(sentence.text, voice: voice), reference: sentence.text)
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

/// 跑哪几组、表格放哪,从环境变量读。
enum ExperimentSetup {
    private static let env = ProcessInfo.processInfo.environment
    static let modules = (env["VELA_ASR_EXPERIMENT"] ?? "").split(separator: ",").compactMap { TranscriberModuleKind(rawValue: String($0)) }
    static let voices = (env["VELA_ASR_VOICE"] ?? "Tingting,Meijia").split(separator: ",").map(String.init)
    static let folder = env["VELA_ASR_OUT"].map { URL(fileURLWithPath: $0) } ?? TestTempRoot.url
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
