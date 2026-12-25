import AppKit
import ImageIO
import Session
import Testing
import TestWaits
import UniformTypeIdentifiers
@testable import Vela

/// 外来的图与名字:过大的图不解,藏字的名字不收,移除只删这次写下的那一份
@MainActor
@Suite("附件的上限与清理", .serialized, .timeLimit(.minutes(3)))
struct ComposerAttachmentSafetyTests {
    /// 比像素上限(2 亿)多一点。1 位灰度现造:原始数据 25 MB,存出来几十 KB
    private nonisolated static func hugeImage(_ type: UTType) throws -> Data {
        let (width, height) = (20_001, 10_000)
        let row = (width + 7) / 8
        let provider = try #require(CGDataProvider(data: Data(count: row * height) as CFData))
        let image = try #require(CGImage(width: width, height: height, bitsPerComponent: 1, bitsPerPixel: 1, bytesPerRow: row,
                                         space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(), provider: provider,
                                         decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        return try encode(image, as: type)
    }

    private nonisolated static func encode(_ image: CGImage, as type: UTType, properties: [CFString: Any] = [:]) throws -> Data {
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// 现造放到后台:两亿像素的编码要占几秒,压在主线程上,同时在跑的别的窗口测试会等超时
    private static func huge(_ type: UTType) async throws -> Data {
        try await Task.detached { try hugeImage(type) }.value
    }

    private final class Notices { var all: [String] = [] }

    private func withInput(_ body: @MainActor (ChatInputModel, AttachmentSandbox, Notices) async throws -> Void) async throws {
        let sandbox = try AttachmentSandbox()
        defer { sandbox.clear() }
        let input = ChatInputModel(store: sandbox.store)
        let notices = Notices()
        input.notice = { notices.all.append($0) }
        try await body(input, sandbox, notices)
    }

    private func add(_ sources: [AttachmentSource], to input: ChatInputModel) async {
        await TestWaits.value(input.add(sources), within: .seconds(60))
    }

    private func exists(_ item: ComposerAttachment) -> Bool { FileManager.default.fileExists(atPath: item.attachment.path) }

    @Test("超过像素上限的图不出缩略图")
    func hugeThumbnail() async throws {
        try await withInput { _, sandbox, _ in
            let file = try await sandbox.file("大.png", Self.huge(.png))
            #expect(AttachmentIntake.thumbnail(of: file, maxPixel: 160) == nil)
        }
    }

    @Test("粘贴超过像素上限的图:说图太大,不转码也不存", arguments: [UTType.tiff, .png])
    func hugePaste(type: UTType) async throws {
        try await withInput { input, sandbox, notices in
            let data = try await Self.huge(type)
            await add([.imageData(data, type: type, name: "粘贴的图片")], to: input)
            #expect(input.attachments.isEmpty)
            #expect(notices.all.count == 1 && notices.all[0].contains("图太大"))
            #expect((try? FileManager.default.contentsOfDirectory(atPath: sandbox.root.path))?.isEmpty != false)
        }
    }

    @Test("能藏字的名字不收", arguments: [
        "a\u{E0100}.txt", "a\u{FE00}.txt", "a\u{FE0F}\u{FE0F}.txt", "\u{FE0F}a.txt", "a \u{FE0F}.txt", "a\u{E000}.txt",
        "a\u{F8FF}.txt", "a\u{2800}.txt", "a\u{FFFC}.txt", "a\u{3164}.txt", "a\u{115F}.txt", "a\u{FFA0}.txt", "a\u{180B}.txt",
    ])
    func hidingNames(name: String) {
        #expect(!InputAttachment.isAcceptable(name))
    }

    @Test("表情组成的名字照收", arguments: ["❤\u{FE0F}.txt", "❤\u{FE0F}\u{200D}🔥.txt", "👨\u{200D}👩\u{200D}👧 合照.jpg",
                                   "1\u{FE0F}\u{20E3} 步.md", "👍🏽.png", "☎\u{FE0E}.txt", "🇨🇳 周报.pdf"])
    func emojiNames(name: String) {
        #expect(InputAttachment.isAcceptable(name))
    }

    @Test("移除:这次写下的那一份(粘贴的图、临时目录的副本)删掉,用户的原文件不动")
    func removeDeletesCopies() async throws {
        try await withInput { input, sandbox, _ in
            let mine = try sandbox.file("周报.txt")
            let shot = try sandbox.file("截屏.png", AttachmentSandbox.image(), in: sandbox.shots)
            try await add([.file(mine), .file(shot), .imageData(AttachmentSandbox.image(), type: .png, name: "粘贴的图片")], to: input)
            let items = input.attachments
            #expect(items.count == 3)
            items.forEach { input.removeAttachment($0.id) }
            #expect(!exists(items[1]) && !exists(items[2]))
            #expect(exists(items[0]) && FileManager.default.fileExists(atPath: shot.path))
        }
    }

    @Test("过大的图文件照样能附,缩略图退回文件图标")
    func hugeFileStillAttaches() async throws {
        try await withInput { input, sandbox, notices in
            let file = try await sandbox.file("大.png", Self.huge(.png))
            await add([.file(file)], to: input)
            let item = try #require(input.attachments.first)
            #expect(await ThumbnailLoader.shared.thumbnail(of: file, maxPixel: 160) == nil)
            #expect(item.thumbnail == nil && item.icon != nil && notices.all.isEmpty)
        }
    }

    /// 记下解了几次、最多几张同时在解
    private final class Decoding: @unchecked Sendable {
        private let lock = NSLock()
        private var running = 0
        private(set) var calls = 0
        private(set) var most = 0

        func decode() -> CGImage? {
            lock.withLock {
                calls += 1
                running += 1
                most = max(most, running)
            }
            Thread.sleep(forTimeInterval: 0.02) // 够另一张挤进来;固定这么长,不会一直等
            lock.withLock { running -= 1 }
            return nil
        }
    }

    @Test("缩略图挨个解;解不出的文件没变就不再试,变了重试")
    func oneAtATime() async throws {
        let sandbox = try AttachmentSandbox()
        defer { sandbox.clear() }
        let files = try (0..<6).map { try sandbox.file("\($0).png") }
        let decoding = Decoding()
        let loader = ThumbnailLoader { _, _ in decoding.decode() }
        await TestWaits.bounded(within: .seconds(30)) { @Sendable in
            await withTaskGroup(of: Void.self) { group in
                for file in files + files { group.addTask { _ = await loader.thumbnail(of: file, maxPixel: 160) } }
            }
        }
        #expect(decoding.most == 1 && decoding.calls == 6)
        try Data("换过内容了".utf8).write(to: files[0])
        _ = await loader.thumbnail(of: files[0], maxPixel: 160)
        #expect(decoding.calls == 7)
    }

    @Test("临时目录里上了锁的文件:副本解了锁、移除时删得掉,原文件不动")
    func locked() async throws {
        try await withInput { input, sandbox, notices in
            let manager = FileManager.default
            let shot = try sandbox.file("锁.txt", in: sandbox.shots)
            try manager.setAttributes([.immutable: true], ofItemAtPath: shot.path)
            defer { try? manager.setAttributes([.immutable: false], ofItemAtPath: shot.path) }
            await add([.file(shot)], to: input)
            let item = try #require(input.attachments.first, "\(notices.all)")
            input.removeAttachment(item.id)
            #expect(!exists(item) && manager.fileExists(atPath: shot.path))
            #expect(try manager.contentsOfDirectory(atPath: sandbox.root.path).isEmpty)
        }
    }

    @Test("临时目录里的文件复制失败:不留半份")
    func failedCopy() async throws {
        try await withInput { input, sandbox, notices in
            let manager = FileManager.default
            let shot = try sandbox.file("读不了.txt", in: sandbox.shots)
            try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: shot.path)
            await add([.file(shot)], to: input)
            #expect(input.attachments.isEmpty && notices.all.count == 1)
            #expect(try manager.contentsOfDirectory(atPath: sandbox.root.path).isEmpty)
        }
    }

    @Test("TIFF 转 PNG:朝向保住,位置、作者、拍摄时间去掉")
    func stripsMetadata() async throws {
        try await withInput { input, _, _ in
            let context = try #require(CGContext(data: nil, width: 4, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                                                 space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            let tiff = try Self.encode(try #require(context.makeImage()), as: .tiff, properties: [
                kCGImagePropertyOrientation: 6,
                kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFArtist: "某人", kCGImagePropertyTIFFOrientation: 6],
                kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:12:25 10:00:00"],
                kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 31.2, kCGImagePropertyGPSLatitudeRef: "N"],
            ])
            await add([.imageData(tiff, type: .tiff, name: "粘贴的图片")], to: input)
            let path = try #require(input.attachments.first).attachment.path
            let source = try #require(CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil))
            let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
            #expect(properties[kCGImagePropertyPixelWidth] as? Int == 2 && properties[kCGImagePropertyPixelHeight] as? Int == 4)
            #expect(properties[kCGImagePropertyGPSDictionary] == nil)
            let text = String(describing: properties)
            #expect(!text.contains("某人") && !text.contains("2026:12:25"))
        }
    }

    @Test("旧消息用着的那张再附一次、再移除:不删")
    func removeKeepsOlderCopies() async throws {
        try await withInput { input, sandbox, _ in
            let old = try sandbox.store.save(AttachmentSandbox.image(), name: "旧图.png")
            await add([.file(old)], to: input)
            input.removeAttachment(try #require(input.attachments.first).id)
            #expect(FileManager.default.fileExists(atPath: old.path))
        }
    }
}
