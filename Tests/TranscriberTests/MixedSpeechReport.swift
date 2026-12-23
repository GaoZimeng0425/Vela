import Foundation
import Testing
@testable import Transcriber

/// 要不要默认给词表。规则在第一次跑分前定好,不看着结果改:
/// 混合·词在表里的错误率相对降 20% 以上,纯中文、混合·词不在表里各自最多升 1 个百分点,终稿延迟中位最多多 50ms。
struct VocabularyVerdict {
    struct Change {
        let plain: Double
        let vocabulary: Double
        var rise: Double { vocabulary - plain }
    }

    let inVocabulary: Change
    let outOfVocabulary: Change
    let chinese: Change
    let finalMedianMs: Change

    var enable: Bool {
        // 0.2 与 0.01 在二进制里不精确,留一点余量,免得正好踩线时判反
        let tolerance = 1e-9
        return inVocabulary.plain > 0
            && -inVocabulary.rise / inVocabulary.plain >= 0.2 - tolerance
            && chinese.rise <= 0.01 + tolerance
            && outOfVocabulary.rise <= 0.01 + tolerance
            && finalMedianMs.rise <= 50
    }
}

/// 一次测量:哪个模块、哪种语音、哪一句、给没给词表,识别成了什么。
struct ExperimentRow {
    let module: String
    let voice: String
    let id: String
    let variant: Variant
    let firstMs: Double?
    let finalMs: Double
    let text: String

    var key: String { [module, voice, id, variant.rawValue].joined(separator: "\t") }

    static func load(_ url: URL) throws -> [ExperimentRow] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try String(contentsOf: url, encoding: .utf8).split(separator: "\n").compactMap { line in
            let cells = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard cells.count == 7, let variant = Variant(rawValue: cells[3]), let finalMs = Double(cells[5]) else { return nil }
            return ExperimentRow(
                module: cells[0], voice: cells[1], id: cells[2], variant: variant,
                firstMs: Double(cells[4]), finalMs: finalMs, text: cells[6])
        }
    }

    static func save(_ rows: [ExperimentRow], to url: URL) throws {
        let lines = rows.map { row in
            let text = row.text.replacing("\t", with: " ").replacing("\n", with: " ")
            let first = row.firstMs.map { String(format: "%.1f", $0) } ?? ""
            return [row.module, row.voice, row.id, row.variant.rawValue, first, String(format: "%.1f", row.finalMs), text]
                .joined(separator: "\t")
        }
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
    }
}

/// 一个模块全部语音的汇总。
struct ExperimentReport {
    let rows: [ExperimentRow]
    private let sentences = Dictionary(uniqueKeysWithValues: MixedSpeechCorpus.sentences.map { ($0.id, $0) })

    var text: String {
        var lines: [String] = []
        for voices in [Array(Set(rows.map(\.voice))).sorted()] + Set(rows.map(\.voice)).sorted().map({ [$0] }) {
            lines.append("== 语音 \(voices.joined(separator: "+")) ==")
            for group in MixedSpeechCorpus.Group.allCases {
                let cells = Variant.allCases.map { variant -> String in
                    let picked = pick(variant) { $0.group == group }.filter { voices.contains($0.voice) }
                    return "\(variant.rawValue) \(percent(pooledRate(picked)))(逐句平均 \(percent(meanRate(picked))),\(picked.count) 条)"
                }
                lines.append("\(group.rawValue):\(cells.joined(separator: " | "))")
            }
        }
        for variant in Variant.allCases {
            let picked = pick(variant) { _ in true }
            lines.append("延迟中位(\(variant.rawValue)):首字 \(ms(median(picked.compactMap(\.firstMs)))) 终稿 \(ms(median(picked.map(\.finalMs))))")
        }
        for wordClass in MixedSpeechCorpus.WordClass.allCases {
            let cells = Variant.allCases.map { variant -> String in
                let picked = pick(variant) { $0.wordClass == wordClass }
                let words = picked.flatMap { row in sentences[row.id]?.englishRuns.map { (row, $0) } ?? [] }
                let wrong = words.count { !Self.hears($0.1, in: $0.0.text) }
                return "\(variant.rawValue) \(picked.count) 条 \(words.count) 词错 \(wrong)"
            }
            lines.append("\(wordClass.rawValue):\(cells.joined(separator: " | "))")
        }
        lines.append("按规则默认给词表:\(verdict.enable ? "是" : "否")")
        return lines.joined(separator: "\n")
    }

    var verdict: VocabularyVerdict {
        func change(_ group: MixedSpeechCorpus.Group) -> VocabularyVerdict.Change {
            .init(
                plain: pooledRate(pick(.plain) { $0.group == group }),
                vocabulary: pooledRate(pick(.vocabulary) { $0.group == group }))
        }
        return VocabularyVerdict(
            inVocabulary: change(.mixedInVocabulary), outOfVocabulary: change(.mixedOutOfVocabulary), chinese: change(.chinese),
            finalMedianMs: .init(
                plain: median(pick(.plain) { _ in true }.map(\.finalMs)),
                vocabulary: median(pick(.vocabulary) { _ in true }.map(\.finalMs))))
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

    private func pick(_ variant: Variant, _ matches: (MixedSpeechCorpus.Sentence) -> Bool) -> [ExperimentRow] {
        rows.filter { row in row.variant == variant && sentences[row.id].map(matches) == true }
    }

    private func counts(_ row: ExperimentRow) -> (edits: Int, tokens: Int) {
        let reference = MixedTextMetric.tokens(sentences[row.id]?.text ?? "")
        return (MixedTextMetric.levenshtein(MixedTextMetric.tokens(row.text), reference), reference.count)
    }

    private func pooledRate(_ rows: [ExperimentRow]) -> Double {
        let all = rows.map(counts)
        return Double(all.map(\.edits).reduce(0, +)) / Double(all.map(\.tokens).reduce(0, +))
    }

    private func meanRate(_ rows: [ExperimentRow]) -> Double {
        rows.map { row in Double(counts(row).edits) / Double(counts(row).tokens) }.reduce(0, +) / Double(rows.count)
    }

    private func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return .nan }
        let mid = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
    }

    private func percent(_ value: Double) -> String { String(format: "%.1f%%", value * 100) }
    private func ms(_ value: Double) -> String { String(format: "%.0fms", value) }
}

@Suite("中英混说实验的判定")
struct MixedSpeechReportTests {
    private func verdict(inVocabulary: Double, outOfVocabulary: Double = 0.30, chinese: Double = 0.02, finalMs: Double = 60) -> Bool {
        VocabularyVerdict(
            inVocabulary: .init(plain: 0.50, vocabulary: inVocabulary),
            outOfVocabulary: .init(plain: 0.30, vocabulary: outOfVocabulary),
            chinese: .init(plain: 0.02, vocabulary: chinese),
            finalMedianMs: .init(plain: 60, vocabulary: finalMs)).enable
    }

    @Test("正好踩线算过,任何一条越线就不启用")
    func rule() {
        #expect(verdict(inVocabulary: 0.40))
        #expect(!verdict(inVocabulary: 0.41))
        #expect(verdict(inVocabulary: 0.10, outOfVocabulary: 0.31, chinese: 0.03, finalMs: 110))
        #expect(!verdict(inVocabulary: 0.10, outOfVocabulary: 0.32))
        #expect(!verdict(inVocabulary: 0.10, chinese: 0.04))
        #expect(!verdict(inVocabulary: 0.10, finalMs: 111))
    }

    @Test("英文词认对没有:不计大小写和词内空格,不认半个词")
    func hearsWord() {
        #expect(ExperimentReport.hears("SwiftUI", in: "把 swift UI的页面"))
        #expect(ExperimentReport.hears("API", in: "这个A P I 不对"))
        #expect(ExperimentReport.hears("16 GB", in: "涨到16GB了"))
        #expect(!ExperimentReport.hears("PR", in: "这个 product"))
        #expect(!ExperimentReport.hears("commit", in: "先靠米再说"))
    }
}
