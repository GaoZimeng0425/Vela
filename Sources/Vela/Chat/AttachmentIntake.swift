import AppKit
import CommonTools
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

    /// 指向的图存成附件(ADR-0049 第三轮真机反馈):不走用户附件的上限与提示。
    /// 图是取图路自己截的 JPEG(已压到 1600 像素以内),不必再过解码与大图的校验,存下就是。
    /// 存失败返回 nil(那一处指向就不带图,不提示、不阻塞发送);名字重复的照 `numbered` 让开。
    /// 带 `origin: pointing` 记号:接收侧按它与用户附件分开计数(结构化记号,不靠文件名前缀)
    static func preparePointing(_ data: Data, name: String, avoiding takenNames: Set<String>, store: AttachmentStore) -> InputAttachment? {
        let stems = Set(takenNames.map { ($0 as NSString).deletingPathExtension })
        guard let file = try? store.save(data, name: "\(numbered(name, avoiding: stems)).jpg") else { return nil }
        return InputAttachment(path: file.path, name: file.lastPathComponent, kind: .image, origin: InputAttachment.pointingOrigin)
    }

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
        guard InputAttachment.isAcceptable(url.path) else { throw Refusal(message: "「\(visible(name))」的名字或路径里有换行或看不见的字符,没加。改名后再试") }
        let real = url.resolvingSymlinksInPath()
        guard let values = try? real.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey]),
              FileManager.default.fileExists(atPath: real.path) else { throw Refusal(message: "找不到「\(name)」,没加") }
        if values.isDirectory == true {
            // 应用包这类也记成文件夹:发送前靠种类判断能不能建链接
            return prepared(url, name: name, kind: .folder, origin: key(url), isCopy: false)
        }
        guard values.isRegularFile == true else { throw Refusal(message: "「\(name)」不是普通文件,没加") }
        let stored = store.isTemporary(url) ? try store.copy(url) : url
        let kind: InputAttachment.Kind = isImage(stored.resolvingSymlinksInPath()) ? .image : .file
        return prepared(stored, name: name, kind: kind, origin: key(url), isCopy: stored != url)
    }

    private static func prepare(data: Data, type: UTType, name: String, store: AttachmentStore) throws -> Prepared {
        guard data.count <= maxDataBytes else { throw Refusal(message: "这张图超过 50 MB,没加。先存成文件再添加") }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let size = pictureSize(source) else {
            throw Refusal(message: "读不出这张图,没加")
        }
        guard !ImageFileLoader.isTooLarge(width: size.width, height: size.height) else {
            throw Refusal(message: "这张图太大(\(size.width)×\(size.height) 像素),没加")
        }
        // TIFF(截屏、不少应用的剪贴板给的就是它)转成 PNG:小得多,模型也认
        let converts = type.conforms(to: .tiff)
        let bytes = converts ? try png(from: source, side: max(size.width, size.height)) : data
        let ending = converts ? "png" : type.preferredFilenameExtension ?? "png"
        let file = try store.save(bytes, name: "\(name).\(ending)")
        return prepared(file, name: file.lastPathComponent, kind: .image, origin: key(file), isCopy: true)
    }

    /// 只留画面:原图带的位置、作者、拍摄时间不跟过来。朝向直接转进像素里
    private static func png(from source: CGImageSource, side: Int) throws -> Data {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: side,
        ]
        let data = NSMutableData()
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw Refusal(message: "这张图转不成 PNG,没加")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw Refusal(message: "这张图转不成 PNG,没加") }
        return data as Data
    }

    /// 类型是图片并且 ImageIO 认得出画面;只看扩展名不够
    static func isImage(_ url: URL) -> Bool {
        guard let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType, type.conforms(to: .image),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
        return pictureSize(source) != nil
    }

    private static func pictureSize(_ source: CGImageSource) -> (width: Int, height: Int)? {
        CGImageSourceGetCount(source) > 0 ? ImageFileLoader.pixelSize(of: source) : nil
    }

    /// 缩略图。ImageIO 出缩略图时多半仍要先整张解码,所以过大的直接不解(调用方退回文件图标)。
    /// 界面上要用经 `ThumbnailLoader`,挨个解
    static func thumbnail(of url: URL, maxPixel: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let size = pictureSize(source),
              !ImageFileLoader.isTooLarge(width: size.width, height: size.height) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// 提示里念名字:看不见的换成「?」,免得提示行自己被它带乱
    static func visible(_ name: String) -> String {
        name.map { InputAttachment.isAcceptable(String($0)) ? String($0) : "?" }.joined() // 按字素换:表情别被拆开
    }
}
