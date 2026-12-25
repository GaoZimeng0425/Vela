import AppKit
import ImageIO
import Session
import SwiftUI
import Testing
import TestTempRoot
import TestWaits
import UniformTypeIdentifiers
@testable import Vela

/// 一套自己的目录:附件库、假的系统临时目录、用户的文件
@MainActor
struct AttachmentSandbox {
    let base = TestTempRoot.url.appendingPathComponent("vela-attach-\(UUID().uuidString)", isDirectory: true)
    var root: URL { base.appendingPathComponent("store", isDirectory: true) }
    var shots: URL { base.appendingPathComponent("shots", isDirectory: true) }
    var files: URL { base.appendingPathComponent("files", isDirectory: true) }
    var store: AttachmentStore { AttachmentStore(root: root, temporaryRoots: [shots]) }

    init() throws {
        for directory in [shots, files] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    func clear() { try? FileManager.default.removeItem(at: base) }

    func file(_ name: String, _ data: Data = Data("内容".utf8), in directory: URL? = nil) throws -> URL {
        let url = (directory ?? files).appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    static func image(_ type: UTType = .png) throws -> Data {
        let context = try #require(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(NSColor.systemTeal.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    static func permissions(_ url: URL) throws -> Int {
        try #require(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }
}

@MainActor
@Suite("草稿里的附件", .timeLimit(.minutes(2)))
struct ComposerAttachmentTests {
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
        await TestWaits.value(input.add(sources), within: .seconds(20))
    }

    @Test("文件、文件夹、图片分得清;扩展名是图、内容不是图的按文件收")
    func kinds() async throws {
        try await withInput { input, sandbox, notices in
            let text = try sandbox.file("周报.txt")
            let picture = try sandbox.file("图.png", AttachmentSandbox.image())
            let fake = try sandbox.file("假.png")
            await add([.file(text), .file(picture), .file(fake), .file(sandbox.files)], to: input)
            #expect(input.attachments.map(\.attachment.kind) == [.file, .image, .file, .folder])
            #expect(input.attachments[0].attachment.path == text.standardizedFileURL.path)
            #expect(notices.all.isEmpty && input.pendingIntakes == 0)
        }
    }

    @Test("同一路径不重复加;一句最多 10 个,多出的如实说")
    func dedupeAndLimit() async throws {
        try await withInput { input, sandbox, notices in
            let files = try (0..<12).map { try AttachmentSource.file(sandbox.file("\($0).txt")) }
            await add([files[0], files[0]], to: input)
            await add([files[0]], to: input)
            #expect(input.attachments.count == 1 && notices.all.isEmpty)
            await add(files, to: input)
            #expect(input.attachments.count == 10)
            #expect(notices.all == [AttachmentIntake.overLimit(2)])
        }
    }

    @Test("名字带换行、双向控制或零宽字符的不收,说明原因;表情名照收",
          arguments: ["a\nb.txt", "gpj\u{202E}.exe", "a\u{200B}b.txt", "a\u{2066}b"])
    func badNames(name: String) async throws {
        try await withInput { input, sandbox, notices in
            try await add([.file(sandbox.file(name)), .file(sandbox.file("👨\u{200D}👩 合照.txt"))], to: input)
            #expect(input.attachments.map(\.attachment.name) == ["👨\u{200D}👩 合照.txt"])
            #expect(notices.all.count == 1 && !notices.all[0].contains(name))
        }
    }

    @Test("不存在的路径不收,说明原因")
    func missing() async throws {
        try await withInput { input, sandbox, notices in
            await add([.file(sandbox.files.appendingPathComponent("没有.txt"))], to: input)
            #expect(input.attachments.isEmpty && notices.all.count == 1)
        }
    }

    @Test("图片数据与临时目录里的文件存进附件目录:目录 0700、文件 0600;TIFF 转成 PNG")
    func stores() async throws {
        try await withInput { input, sandbox, _ in
            let shot = try sandbox.file("截屏.png", AttachmentSandbox.image(), in: sandbox.shots)
            try await add([.file(shot), .imageData(AttachmentSandbox.image(.tiff), type: .tiff, name: "粘贴的图片")], to: input)
            #expect(input.attachments.map(\.attachment.name) == ["截屏.png", "粘贴的图片.png"])
            for item in input.attachments {
                let url = URL(fileURLWithPath: item.attachment.path)
                #expect(item.attachment.path.hasPrefix(sandbox.root.path) && item.attachment.kind == .image)
                #expect(try AttachmentSandbox.permissions(url) == 0o600)
                #expect(try AttachmentSandbox.permissions(url.deletingLastPathComponent()) == 0o700)
            }
            #expect(try AttachmentSandbox.permissions(sandbox.root) == 0o700)
            await add([.file(shot)], to: input) // 同一张截屏再拖一次:不重复
            #expect(input.attachments.count == 2)
            #expect(await TestWaits.untilOnMain { input.attachments.allSatisfy { $0.thumbnail != nil } })
        }
    }

    @Test("清理只删过期的附件目录,链接与别的东西不动、也不顺着链接删")
    func prune() async throws {
        try await withInput { _, sandbox, _ in
            let manager = FileManager.default
            let old = try sandbox.store.save(Data("旧".utf8), name: "旧.txt").deletingLastPathComponent()
            let new = try sandbox.store.save(Data("新".utf8), name: "新.txt").deletingLastPathComponent()
            let outside = try sandbox.file("别删.txt")
            let link = sandbox.root.appendingPathComponent(UUID().uuidString)
            try manager.createSymbolicLink(at: link, withDestinationURL: sandbox.files)
            let other = try sandbox.file("note", in: sandbox.root)
            let past = Date(timeIntervalSinceNow: -40 * 86_400)
            for url in [old, other, sandbox.files] {
                try manager.setAttributes([.modificationDate: past], ofItemAtPath: url.path)
            }
            sandbox.store.prune(keepingDays: 30)
            #expect(!manager.fileExists(atPath: old.path))
            #expect([new, link, outside, other].allSatisfy { manager.fileExists(atPath: $0.path) })
        }
    }

    @Test("文件承诺:交来的文件收紧权限后加入;等不到就不再等")
    func promises() async throws {
        try await withInput { input, sandbox, notices in
            let delivered = try sandbox.file("照片.png", AttachmentSandbox.image(), in: sandbox.store.makeDirectory())
            let deliver = input.expectDeliveries(1, timeout: .seconds(30))
            #expect(input.pendingIntakes == 1)
            deliver(delivered, nil)
            #expect(await TestWaits.untilOnMain { input.pendingIntakes == 0 && input.attachments.count == 1 })
            #expect(try AttachmentSandbox.permissions(delivered) == 0o600)

            let late = input.expectDeliveries(1, timeout: .milliseconds(20))
            #expect(await TestWaits.untilOnMain { input.pendingIntakes == 0 })
            #expect(notices.all.count == 1)
            late(delivered, nil)
            #expect(input.pendingIntakes == 0)
        }
    }
}
