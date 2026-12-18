import Foundation
import Testing
@testable import Transcriber

/// 工单 04:中英混合字错率口径(中文按字、英文按词,忽略标点,大小写不敏感)。
@Suite("中英混合字错率", .timeLimit(.minutes(1)))
struct MixedTextMetricTests {
    @Test("分词:中文按字、连续拉丁/数字按词、标点(含连字符与全角)忽略、大小写不敏感")
    func tokens() {
        #expect(MixedTextMetric.tokens("把 SwiftUI 的 view 重构一下") ==
                ["把", "swiftui", "的", "view", "重", "构", "一", "下"])
        #expect(MixedTextMetric.tokens("你好,世界!Hello, GPT-4。") ==
                ["你", "好", "世", "界", "hello", "gpt", "4"])
        #expect(MixedTextMetric.tokens("") == [])
        #expect(MixedTextMetric.tokens("…—「」") == [])
    }

    @Test("完全一致 → 0;标点与大小写差异不算错")
    func identical() {
        #expect(MixedTextMetric.errorRate(hyp: "把SwiftUI的view重构一下。", ref: "把 SwiftUI 的 View 重构一下!") == 0)
    }

    @Test("中文按字计(视图/界面两处各计一次);英文整词替换按词计")
    func substitutions() {
        #expect(MixedTextMetric.errorRate(hyp: "把视图重构一下", ref: "把界面重构一下")! == 2.0 / 7)
        #expect(MixedTextMetric.errorRate(hyp: "open the file", ref: "open a file")! == 1.0 / 3)
    }

    @Test("混合:一词换一词 + 一词删除,编辑距离 2")
    func mixed() {
        // ref = [把, swiftui, 的, view, 重, 构](6);hyp = [把, xcode, 的, 重, 构](5)
        // 最佳对齐:swiftui→xcode(替换)、view 删除 → 距离 2
        #expect(MixedTextMetric.errorRate(hyp: "把 xcode 的重构", ref: "把 SwiftUI 的 view 重构")! == 2.0 / 6)
    }

    @Test("参考为空:口径失效,返回 nil(调用方按缺失计)")
    func emptyRef() {
        #expect(MixedTextMetric.errorRate(hyp: "多出来的", ref: "") == nil)
        #expect(MixedTextMetric.errorRate(hyp: "", ref: "") == 0)
    }
}

/// 工单 04:语料目录 = 同名 .wav + .txt 配对,孤立文件要报告。
@Suite("基线语料目录", .timeLimit(.minutes(1)))
struct BaselineCorpusTests {
    private func makeDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "baseline-corpus-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func write(_ text: String, _ name: String, to dir: URL) throws {
        try Data(text.utf8).write(to: dir.appending(path: name))
    }

    @Test("同名配对、按文件名排序、参考文本去首尾空白;孤立 wav/txt 各自报告")
    func pairing() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data([0]).write(to: dir.appending(path: "02-b.wav"))
        try Data([0]).write(to: dir.appending(path: "10-c.wav"))   // 排序按名:10 在 02 后
        try write("打开备忘录\n", "02-b.txt", to: dir)
        try write("重构一下", "10-c.txt", to: dir)
        try Data([0]).write(to: dir.appending(path: "03-孤儿.wav"))
        try write("没有录音", "04-孤儿.txt", to: dir)
        try write("不是语料", "README.md", to: dir)                  // 无关扩展名忽略

        let (items, orphans) = try BaselineCorpus.load(dir: dir)
        #expect(items.map(\.id) == ["02-b", "10-c"])
        #expect(items.first?.reference == "打开备忘录")
        #expect(orphans.wavWithoutText == ["03-孤儿"])
        #expect(orphans.textWithoutWav == ["04-孤儿"])
    }

    @Test("扩展名大小写不敏感(.WAV/.TXT 也认)")
    func caseInsensitiveExtensions() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data([0]).write(to: dir.appending(path: "a.WAV"))
        try write("ref", "a.TXT", to: dir)
        let (items, orphans) = try BaselineCorpus.load(dir: dir)
        #expect(items.count == 1)
        #expect(orphans.wavWithoutText.isEmpty && orphans.textWithoutWav.isEmpty)
    }

    @Test("参考文本读不出(非 UTF-8):如实抛错,不冒充空参考")
    func unreadableReferenceThrows() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data([0xFF, 0xFE, 0x00]).write(to: dir.appending(path: "a.wav"))
        try Data([0xFF, 0xFE, 0xD8, 0x00]).write(to: dir.appending(path: "a.txt"))  // 非 UTF-8
        #expect(throws: (any Error).self) { _ = try BaselineCorpus.load(dir: dir) }
    }

    @Test("空目录:无条目、无孤儿")
    func empty() throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (items, orphans) = try BaselineCorpus.load(dir: dir)
        #expect(items.isEmpty)
        #expect(orphans.wavWithoutText.isEmpty && orphans.textWithoutWav.isEmpty)
    }
}
