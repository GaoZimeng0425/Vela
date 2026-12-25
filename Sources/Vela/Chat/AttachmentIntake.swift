import AppKit
import ImageIO
import Session
import UniformTypeIdentifiers

/// 要添加的一件:磁盘上的文件或文件夹,或剪贴板、拖放给的一块图片数据
enum AttachmentSource: Sendable {
    case file(URL)
    case imageData(Data, type: UTType, name: String)
}

/// 添加附件时的校验与存盘。读文件头、复制、转码都在这里,在后台跑
enum AttachmentIntake {
    /// 一句话最多带几个
    static let limit = 10
    /// 一块图片数据最大收多少
    static let maxDataBytes = 50 * 1_024 * 1_024

    struct Prepared: Sendable {
        let attachment: InputAttachment
        /// 去重用:用户给的那个文件;图片数据没有来处,按存下的那一份
        let origin: String
        /// 附件目录里的这一份是这次写的(可以删)
        let isCopy: Bool
        let icon: NSImage
    }

    struct Outcome: Sendable {
        var accepted: [Prepared] = []
        var notices: [String] = []
    }

    private struct Refusal: Error { let message: String }

    /// `taken`:草稿里已经有的来处;`takenNames`:已经有的名字(图片数据按序号起名);`capacity`:还能加几个。
    /// 超出的不存盘,连同 `alreadyOver` 只如实说一句
    static func prepare(_ sources: [AttachmentSource], store: AttachmentStore, taken: Set<String>, takenNames: Set<String>,
                        capacity: Int, alreadyOver: Int = 0) -> Outcome {
        var outcome = Outcome()
        var seen = taken
        var stems = Set(takenNames.map { ($0 as NSString).deletingPathExtension })
        var over = alreadyOver
        for source in sources {
            if case .file(let url) = source, seen.contains(key(url)) { continue }
            guard outcome.accepted.count < capacity else { over += 1; continue }
            do {
                let prepared = try prepare(source, store: store, stems: stems)
                seen.insert(prepared.origin)
                stems.insert((prepared.attachment.name as NSString).deletingPathExtension)
                outcome.accepted.append(prepared)
            } catch let refusal as Refusal {
                outcome.notices.append(refusal.message)
            } catch {
                outcome.notices.append("附件没加上:\(error.localizedDescription)")
            }
        }
        if over > 0 { outcome.notices.append(overLimit(over)) }
        return outcome
    }

    static func overLimit(_ count: Int) -> String { "一句最多带 \(limit) 个附件,多出的 \(count) 个没加" }

    static func key(_ url: URL) -> String { url.standardizedFileURL.path }

    private static func prepare(_ source: AttachmentSource, store: AttachmentStore, stems: Set<String>) throws -> Prepared {
        switch source {
        case .file(let url): try prepare(file: url, store: store)
        case .imageData(let data, let type, let name):
            try prepare(data: data, type: type, name: numbered(name, avoiding: stems), store: store)
        }
    }

    /// 「粘贴的图片」「粘贴的图片 2」…:读屏靠名字分得清是哪一个
    private static func numbered(_ name: String, avoiding stems: Set<String>) -> String {
        guard stems.contains(name) else { return name }
        return (2...).lazy.map { "\(name) \($0)" }.first { !stems.contains($0) } ?? name
    }

    private static func prepared(_ url: URL, name: String, kind: InputAttachment.Kind, origin: String, isCopy: Bool) -> Prepared {
        Prepared(attachment: .init(path: url.path, name: name, kind: kind), origin: origin, isCopy: isCopy,
                 icon: NSWorkspace.shared.icon(forFile: url.path))
    }

    private static func prepare(file url: URL, store: AttachmentStore) throws -> Prepared {
        let url = url.standardizedFileURL
        let name = url.lastPathComponent
        // 整条路径都要交给模型,上级目录名里藏东西一样不收
        guard isAcceptable(url.path) else { throw Refusal(message: "「\(visible(name))」的名字或路径里有换行或看不见的字符,没加。改名后再试") }
        let real = url.resolvingSymlinksInPath()
        guard let values = try? real.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isPackageKey]),
              FileManager.default.fileExists(atPath: real.path) else { throw Refusal(message: "找不到「\(name)」,没加") }
        if values.isDirectory == true {
            let kind: InputAttachment.Kind = values.isPackage == true ? .file : .folder
            return prepared(url, name: name, kind: kind, origin: key(url), isCopy: false)
        }
        guard values.isRegularFile == true else { throw Refusal(message: "「\(name)」不是普通文件,没加") }
        let stored = store.isTemporary(url) ? try store.copy(url) : url
        let kind: InputAttachment.Kind = isImage(stored.resolvingSymlinksInPath()) ? .image : .file
        return prepared(stored, name: name, kind: kind, origin: key(url), isCopy: stored != url)
    }

    private static func prepare(data: Data, type: UTType, name: String, store: AttachmentStore) throws -> Prepared {
        guard data.count <= maxDataBytes else { throw Refusal(message: "这张图超过 50 MB,没加。先存成文件再添加") }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), hasPicture(source) else {
            throw Refusal(message: "读不出这张图,没加")
        }
        // TIFF(截屏、不少应用的剪贴板给的就是它)转成 PNG:小得多,模型也认
        let converts = type.conforms(to: .tiff)
        let bytes = converts ? try png(from: source) : data
        let ending = converts ? "png" : type.preferredFilenameExtension ?? "png"
        let file = try store.save(bytes, name: "\(name).\(ending)")
        return prepared(file, name: file.lastPathComponent, kind: .image, origin: key(file), isCopy: true)
    }

    private static func png(from source: CGImageSource) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw Refusal(message: "这张图转不成 PNG,没加")
        }
        CGImageDestinationAddImageFromSource(destination, source, 0, nil)
        guard CGImageDestinationFinalize(destination) else { throw Refusal(message: "这张图转不成 PNG,没加") }
        return data as Data
    }

    /// 类型是图片并且 ImageIO 认得出画面;只看扩展名不够
    static func isImage(_ url: URL) -> Bool {
        guard let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType, type.conforms(to: .image),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
        return hasPicture(source)
    }

    private static func hasPicture(_ source: CGImageSource) -> Bool {
        guard CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return false }
        return properties[kCGImagePropertyPixelWidth] != nil
    }

    /// 缩略图:ImageIO 按目标尺寸解,不把整张大图解出来
    static func thumbnail(of url: URL, maxPixel: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// 名字是外来文字:控制字符、换行、看不见的与改变书写方向的字符都不收。
    /// 零宽连接符只在表情之间放行(👨‍👩‍👧 这类靠它拼)
    static func isAcceptable(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars)
        return scalars.indices.allSatisfy { index in
            let scalar = scalars[index]
            if scalar == "\u{200D}" {
                return index > 0 && index + 1 < scalars.count && isEmojiPart(scalars[index - 1]) && isEmojiPart(scalars[index + 1])
            }
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .unassigned: return false
            default: return !scalar.properties.isDefaultIgnorableCodePoint || scalar.properties.isVariationSelector
            }
        }
    }

    private static func isEmojiPart(_ scalar: Unicode.Scalar) -> Bool {
        !scalar.isASCII && (scalar.properties.isEmoji || scalar.properties.isVariationSelector)
    }

    /// 提示里念名字:看不见的换成「?」,免得提示行自己被它带乱
    static func visible(_ name: String) -> String {
        String(String.UnicodeScalarView(name.unicodeScalars.map { isAcceptable(String($0)) ? $0 : "?" }))
    }
}
