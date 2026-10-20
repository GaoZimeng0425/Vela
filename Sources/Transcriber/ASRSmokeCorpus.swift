import Foundation

/// `--selftest asr-smoke`(工单 04):用系统合成语音(`/usr/bin/say`)一键生成冒烟语料
/// ——同名 `.wav`(16k 16-bit PCM)+ `.txt` 参考文本,写进语料目录。CLI 路径,不进单测。
///
/// TTS 音 ≠ 真人音:只验证跑分工具链路,数字不当作识别基线;基线语料按工单 05 由真人录制。
public enum ASRSmokeCorpus {
    /// 中文句优先用中文语音(装了 Tingting 才像话;没装回落默认语音)。
    private static let chineseVoice = "Tingting"

    private static let sentences: [(id: String, text: String, chinese: Bool)] = [
        ("01-zh-日常", "打开备忘录,新建一条笔记", true),
        ("02-zh-技术", "把这段代码重构一下", true),
        ("03-en-daily", "open the notes app and create a new file", false),
        ("04-en-tech", "refactor this module and run the tests", false),
        ("05-mix-指令", "把 SwiftUI 的 view 重构一下", true),
        ("06-mix-名词", "在 markdown 里记录 GPT 的输出", true),
    ]

    public static func generate(dir: URL? = nil) async {
        let target = dir ?? BaselineCorpus.defaultDir
        do {
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        } catch {
            print("[asr-smoke] 建目录失败:\(error)")
            return
        }
        print("[asr-smoke] 生成到 \(target.path)(say 合成;只验工具链路,基线数字以工单 05 真人语料为准)")

        var ok = 0
        for sentence in sentences {
            let wav = target.appending(path: "\(sentence.id).wav")
            do {
                try Data(sentence.text.utf8).write(to: target.appending(path: "\(sentence.id).txt"))
                try synthesize(text: sentence.text, to: wav, chinese: sentence.chinese)
                ok += 1
                print("[asr-smoke] \(sentence.id).wav ← \"\(sentence.text)\"")
            } catch {
                print("[asr-smoke] \(sentence.id): 失败 \(error)")
            }
        }
        print("[asr-smoke] 完成 \(ok)/\(sentences.count) 条;接着跑 `--selftest asr-baseline\(dir == nil ? "" : " \(target.path)")`。")
    }

    /// `say -o …`:先用中文语音,没装再回落默认语音。
    private static func synthesize(text: String, to wav: URL, chinese: Bool) throws {
        func run(voice: String?) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            var arguments = ["-o", wav.path, "--file-format=WAVE", "--data-format=LEI16@16000"]
            if let voice { arguments += ["-v", voice] }
            arguments.append(text)
            process.arguments = arguments
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw NSError(domain: "asr-smoke", code: Int(process.terminationStatus),
                              userInfo: [NSLocalizedDescriptionKey: "say 退出码 \(process.terminationStatus)"])
            }
        }
        if chinese {
            do { try run(voice: chineseVoice) } catch { try run(voice: nil) }
        } else {
            try run(voice: nil)
        }
    }
}
