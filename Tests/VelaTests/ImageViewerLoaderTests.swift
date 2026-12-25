import Foundation
import ImageIO
import Testing
import TestTempRoot
import UniformTypeIdentifiers
@testable import Vela

/// 看大图的取图口径:原尺寸、摆正方向、动图按帧出;原文件不是当时那份就用存下的
@Suite("看大图的取图", .timeLimit(.minutes(1)))
struct ImageViewerLoaderTests {
    private let root = TestTempRoot.url.appendingPathComponent("viewer-loader-\(UUID().uuidString)")
    /// 存下的那份宽 40,原文件宽 400:按宽认得出开的是哪一份
    private static let storedWidth = 40
    private static let originalWidth = 400

    private func write(_ name: String, type: UTType = .png, width: Int, height: Int = 20, frames: Int = 1,
                       properties: [CFString: Any] = [:]) throws -> URL {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent(name)
        let frame = try ViewerImages.bitmap(width: width, height: height)
        let writer = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, frames, nil))
        for _ in 0..<frames { CGImageDestinationAddImage(writer, frame, properties as CFDictionary) }
        #expect(CGImageDestinationFinalize(writer))
        return url
    }

    private func width(original: String?, stored: URL, at: Date?,
                       loader: ViewerImageLoader = ViewerImageLoader()) async throws -> Int {
        try await loader.picture(from: .sent(originalPath: original, stored: stored, at: at)).image.width
    }

    private var later: Date { Date().addingTimeInterval(60) }

    @Test("原文件没改过:开原文件,链接也解开")
    func original() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let stored = try write("stored.png", width: Self.storedWidth)
        let original = try write("original.png", width: Self.originalWidth)
        #expect(try await width(original: original.path, stored: stored, at: later) == Self.originalWidth)
        let link = root.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
        #expect(try await width(original: link.path, stored: stored, at: later) == Self.originalWidth)
    }

    @Test("改过、不在、没给路径、消息没有时间、不是图:用存下的那份")
    func fallsBack() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let stored = try write("stored.png", width: Self.storedWidth)
        let original = try write("original.png", width: Self.originalWidth)
        let text = root.appendingPathComponent("text.png")
        try Data("<html>404</html>".utf8).write(to: text)
        let before = Date().addingTimeInterval(-3_600)
        #expect(try await width(original: original.path, stored: stored, at: before) == Self.storedWidth)
        #expect(try await width(original: original.path + ".没有", stored: stored, at: later) == Self.storedWidth)
        #expect(try await width(original: nil, stored: stored, at: later) == Self.storedWidth)
        #expect(try await width(original: original.path, stored: stored, at: nil) == Self.storedWidth)
        #expect(try await width(original: text.path, stored: stored, at: later) == Self.storedWidth)
    }

    @Test("原文件是管道:不打开,用存下的那份")
    func pipe() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let stored = try write("stored.png", width: Self.storedWidth)
        let fifo = root.appendingPathComponent("pipe.png")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        #expect(try await width(original: fifo.path, stored: stored, at: later) == Self.storedWidth)
    }

    @Test("原文件太大:不解,用存下的那份")
    func tooLarge() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let stored = try write("stored.png", width: Self.storedWidth)
        let original = try write("original.png", width: Self.originalWidth)
        let loader = ViewerImageLoader { width, _ in width > 100 }
        #expect(try await width(original: original.path, stored: stored, at: later, loader: loader) == Self.storedWidth)
    }

    @Test("照片按拍摄方向摆正,一个像素不少")
    func upright() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = try write("photo.jpg", type: .jpeg, width: 400, height: 200,
                              properties: [kCGImagePropertyOrientation: 6])
        let picture = try await ViewerImageLoader().picture(from: .draft(photo))
        #expect(picture.image.width == 200 && picture.image.height == 400 && picture.animation == nil)
    }

    @Test("动图按帧出,帧间隔写 0 的放慢")
    func animated() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let gif = try write("move.gif", type: .gif, width: 40, frames: 3)
        let picture = try await ViewerImageLoader().picture(from: .draft(gif))
        let animation = try #require(picture.animation)
        #expect(animation.count == 3)
        let frame = try #require(await animation.frame(at: 2))
        #expect(frame.image.width == 40 && frame.seconds >= 0.02)
    }

    @Test("待发的读不出来就抛错")
    func unreadable() async {
        await #expect(throws: (any Error).self) {
            try await ViewerImageLoader().picture(from: .draft(root.appendingPathComponent("没有.png")))
        }
    }
}
