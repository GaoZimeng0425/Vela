import Foundation

/// 基线语料目录(工单 04):同名 `.wav`(录音)+ `.txt`(UTF-8 参考文本)配对,按文件名排序。
/// 放本机数据目录(默认 `~/Library/Application Support/Vela/asr-corpus`),不进代码仓库。
public enum BaselineCorpus {
    /// 参考文本读不出(编码/权限):如实失败,不冒充空参考。
    public struct ReferenceReadError: LocalizedError {
        let file: String
        public var errorDescription: String? { "参考文本读不出:\(file)" }
    }
    public static var defaultDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appending(path: "Vela/asr-corpus")
    }

    public struct Item: Sendable, Equatable {
        /// 文件名去扩展名(如 `03-混合-把swiftui重构`)
        public let id: String
        public let wav: URL
        public let reference: String
    }

    /// 配不上的文件(只有录音或只有参考文本),跑分前应处理。
    public struct Orphans: Equatable, Sendable {
        public let wavWithoutText: [String]
        public let textWithoutWav: [String]
        public var isEmpty: Bool { wavWithoutText.isEmpty && textWithoutWav.isEmpty }
    }

    /// 读目录:同名配对、按 id 排序、参考文本去首尾空白;扩展名大小写不敏感。
    public static func load(dir: URL) throws -> (items: [Item], orphans: Orphans) {
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { !$0.hasDirectoryPath }

        var wavs: [String: URL] = [:]
        var texts: [String: String] = [:]
        for url in files {
            let id = url.deletingPathExtension().lastPathComponent
            switch url.pathExtension.lowercased() {
            case "wav": wavs[id] = url
            case "txt":
                do {
                    texts[id] = try String(contentsOf: url, encoding: .utf8)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                } catch {
                    throw ReferenceReadError(file: url.lastPathComponent)
                }
            default: break  // 无关文件(README 等)忽略
            }
        }

        let ids = (Set(wavs.keys).union(texts.keys)).sorted()
        var items: [Item] = []
        var orphanWav: [String] = []
        var orphanText: [String] = []
        for id in ids {
            if let wav = wavs[id], let reference = texts[id] {
                items.append(Item(id: id, wav: wav, reference: reference))
            } else if wavs[id] != nil {
                orphanWav.append(id)
            } else if texts[id] != nil {
                orphanText.append(id)
            }
        }
        return (items, Orphans(wavWithoutText: orphanWav, textWithoutWav: orphanText))
    }
}
