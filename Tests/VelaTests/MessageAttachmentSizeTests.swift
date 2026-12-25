import AppKit
import SwiftUI
import Testing
import TestWaits
@testable import Vela

@MainActor
@Suite("气泡里图片附件的大小", .timeLimit(.minutes(1)))
struct MessageAttachmentSizeTests {
    private static func picture(_ width: Int, _ height: Int) throws -> Data {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(NSColor.systemTeal.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        return try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
    }

    /// 框比图宽的话,竖图两边会空出一截
    @Test("外框贴着图:横、竖、方都不留空;太长太小的有个最小边", arguments: [
        (600, 300, CGSize(width: 180, height: 90)),
        (400, 600, CGSize(width: 93, height: 140)),
        (600, 600, CGSize(width: 140, height: 140)),
        (100, 2_000, CGSize(width: 44, height: 140)),
        (40, 40, CGSize(width: 44, height: 44)),
    ])
    func hugsPicture(width: Int, height: Int, expected: CGSize) async throws {
        let sandbox = try AttachmentSandbox()
        defer { sandbox.clear() }
        let file = try sandbox.file("图.png", Self.picture(width, height))
        let host = NSHostingView(rootView: MessageAttachments(attachments: [
            .init(name: "图.png", isImage: true, thumbnail: file, originalPath: nil),
        ]))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        window.alphaValue = 0
        window.orderBack(nil)
        let fits = await TestWaits.untilOnMain(within: .seconds(20)) {
            abs(host.fittingSize.width - expected.width) < 1 && abs(host.fittingSize.height - expected.height) < 1
        }
        #expect(fits, "\(width)×\(height) 画成了 \(host.fittingSize),应为 \(expected)")
    }
}
