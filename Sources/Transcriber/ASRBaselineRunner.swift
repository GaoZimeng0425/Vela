import Foundation

/// `--selftest asr-baseline`(工单 04):对本机语料目录逐条跑系统识别,输出每条与汇总的
/// 字错率、首字延迟、终稿延迟,并标明所用转写模块。CLI/真机验证路径,不进单测
/// (纯逻辑口径见 `MixedTextMetric` / `BaselineCorpus`,有单测)。
///
/// 延迟口径(与 `--selftest asr` 一致):首字 = `begin()` **调用**起(含其耗时)→ 首个
/// 部分结果;终稿 = `endAndFinalize()` 调用 → 返回。wav 文件整段快喂,延迟衡量的是
/// 管道处理,模块之间可比,不代表真机按住说话的绝对值。
public enum ASRBaselineRunner {
    /// 一个被测转写模块(工单 06 注册第二种后,同一命令即可对比)。
    public struct Module: Sendable {
        public let label: String
        public let make: @Sendable (URL) -> any Transcribing

        public init(label: String, make: @escaping @Sendable (URL) -> any Transcribing) {
            self.label = label
            self.make = make
        }
    }

    /// 对照双模块(工单 23):同语料、同终稿段,只差实时段的系统转写模块。
    public static let defaultModules: [Module] = [
        Module(label: "SpeechAnalyzer(通用)+系统定稿直通") { wav in
            HybridTranscriber(engine: SpeechAnalyzerEngine(input: .wavFile(wav), module: .generic), finalizer: SystemFinalDraft())
        },
        Module(label: "DictationTranscriber(听写专用)+系统定稿直通") { wav in
            HybridTranscriber(engine: SpeechAnalyzerEngine(input: .wavFile(wav), module: .dictation), finalizer: SystemFinalDraft())
        }
    ]

    public static func run(dir: URL? = nil, modules: [Module] = defaultModules) async {
        let corpusDir = dir ?? BaselineCorpus.defaultDir
        printHelp(corpusDir: corpusDir)

        guard FileManager.default.fileExists(atPath: corpusDir.path) else {
            print("[asr-baseline] 语料目录不存在。先跑 `--selftest asr-smoke` 生成冒烟语料,或按上方格式放置。")
            return
        }
        let items: [BaselineCorpus.Item]
        let orphans: BaselineCorpus.Orphans
        do {
            (items, orphans) = try BaselineCorpus.load(dir: corpusDir)
        } catch {
            print("[asr-baseline] 读目录失败:\(error)")
            return
        }
        if !orphans.isEmpty {
            print("[asr-baseline] 孤立文件(不参与跑分):缺参考文本 \(orphans.wavWithoutText);缺录音 \(orphans.textWithoutWav)")
        }
        guard !items.isEmpty else {
            print("[asr-baseline] 语料目录里没有可配对条目。")
            return
        }
        print("[asr-baseline] \(items.count) 条语料,字错率口径:中文按字、英文按词,忽略标点,大小写不敏感。\n")

        let clock = ContinuousClock()
        for module in modules {
            print("== 模块:\(module.label) ==")
            var rates: [Double] = []
            var firsts: [Double] = []
            var finals: [Double] = []
            var failures = 0

            var stats = Stats()
            for item in items {
                do {
                    let result = try await measure(item, module: module, clock: clock)
                    stats.add(result)
                    print(itemLine(item, result: result))
                } catch {
                    failures += 1
                    print("[asr-baseline] \(item.id): 失败 \(error)")
                }
            }
            printSummary(module: module, total: items.count, failures: failures, stats: stats)
        }
    }

    /// 一个模块的累计统计(均值/中位在汇总时算)。
    private struct Stats {
        var rates: [Double] = []
        var firsts: [Double] = []
        var finals: [Double] = []
        /// 参考为空、错率口径失效的条数(汇总要写明,不与失败混同)
        var withoutReference = 0

        mutating func add(_ result: (rate: Double?, firstMs: Double?, finalMs: Double, text: String)) {
            if let rate = result.rate { rates.append(rate) } else { withoutReference += 1 }
            if let first = result.firstMs { firsts.append(first) }
            finals.append(result.finalMs)
        }
    }

    /// 单条测量:begin → 首个部分结果(首字延迟)→ endAndFinalize(终稿延迟 + 文本)。
    /// endAndFinalize 抛错时 consumer 由 defer 兜底取消,不泄漏流消费任务。
    private static func measure(
        _ item: BaselineCorpus.Item, module: Module, clock: ContinuousClock
    ) async throws -> (rate: Double?, firstMs: Double?, finalMs: Double, text: String) {
        let transcriber = module.make(item.wav)
        let beginAt = clock.now
        let stream = try await transcriber.begin()
        let metrics = FirstPartial()
        let consumer = Task {
            for await partial in stream {
                await metrics.note(ASRSelftest.elapsedMs(since: beginAt))
            }
        }
        defer { consumer.cancel() }  // 成功路径已 await,此处只兜异常路径
        // 与 --selftest asr 同拍:给实时段出部分结果的时间(文件模式音频已绑定)
        try? await Task.sleep(for: .milliseconds(1_500))
        let finalBeginAt = clock.now
        let finalText = try await transcriber.endAndFinalize().text
        let finalMs = ASRSelftest.elapsedMs(since: finalBeginAt)
        await consumer.value
        return (
            rate: MixedTextMetric.errorRate(hyp: finalText, ref: item.reference),
            firstMs: await metrics.ms,
            finalMs: finalMs,
            text: finalText
        )
    }

    private static func itemLine(
        _ item: BaselineCorpus.Item,
        result: (rate: Double?, firstMs: Double?, finalMs: Double, text: String)
    ) -> String {
        let rate = result.rate.map { String(format: "%.1f%%", $0 * 100) } ?? "n/a(参考为空)"
        let first = result.firstMs.map { String(format: "%.0fms", $0) } ?? "n/a"
        let brief = result.text.prefix(60).replacingOccurrences(of: "\n", with: " ")
        return "[asr-baseline] \(item.id): 错率 \(rate) | 首字 \(first) | 终稿 \(String(format: "%.0fms", result.finalMs)) | \"\(brief)\""
    }

    private static func printSummary(module: Module, total: Int, failures: Int, stats: Stats) {
        let meanRate = stats.rates.isEmpty ? nil : stats.rates.reduce(0, +) / Double(stats.rates.count)
        let rateLabel = meanRate.map { String(format: "%.1f%%", $0 * 100) } ?? "n/a"
        print("[asr-baseline] 汇总(\(module.label)):共 \(total) 条,失败 \(failures);" +
              " 字错率均值 \(rateLabel)(计入 \(stats.rates.count) 条,\(stats.withoutReference) 条参考为空不计);" +
              " 首字中位 \(median(stats.firsts).map { String(format: "%.0fms", $0) } ?? "n/a");" +
              " 终稿中位 \(median(stats.finals).map { String(format: "%.0fms", $0) } ?? "n/a")\n")
    }

    // MARK: - 私有

    /// 首个部分结果的到达时刻(并发安全)。
    private actor FirstPartial {
        private(set) var ms: Double?
        func note(_ elapsed: Double) {
            if ms == nil { ms = elapsed }
        }
    }

    private static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
    }

    private static func printHelp(corpusDir: URL) {
        print("""
        [asr-baseline] 语料格式:目录内同名配对 `<id>.wav`(16-bit PCM WAV,`say` 可生成)+ `<id>.txt`(UTF-8 参考文本);id 即输出行标识,按文件名排序,不进代码仓库。
        [asr-baseline] 语料目录:\(corpusDir.path)(可用参数覆盖);`--selftest asr-smoke [目录]` 一键生成合成冒烟语料。
        """)
    }
}
