import AppKit
import Testing
@testable import Vela

/// 看大图测试共用的桩
actor ViewerStubLoader: ViewerImageLoading {
    private(set) var requests: [ViewerSource] = []
    private var failures: Int

    init(failures: Int = 0) {
        self.failures = failures
    }

    func picture(from source: ViewerSource) async throws -> ViewerPicture {
        requests.append(source)
        if failures > 0 {
            failures -= 1
            throw ViewerImageLoader.Unreadable()
        }
        return ViewerPicture(image: try ViewerImages.bitmap(width: 200, height: 100))
    }
}

@MainActor
final class ViewerStubHome: ImageViewerHome {
    var frames: [AttachmentPlace: CGRect] = [:]
    private(set) var isRestored = false
    private(set) var revealed: [String] = []

    func frameInWindow(of place: AttachmentPlace) -> CGRect? { frames[place] }
    func viewerDidShow(_: AttachmentPlace?) { isRestored = false }
    func viewerDidClose() { isRestored = true }
    func reveal(originalPath: String) { revealed.append(originalPath) }
}

enum ViewerImages {
    struct Failed: Error {}

    static func bitmap(width: Int, height: Int) throws -> CGImage {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw Failed() }
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else { throw Failed() }
        return image
    }

    static func image(_ place: AttachmentPlace, originalPath: String? = nil) -> ViewerImage {
        ViewerImage(place: place, source: .draft(URL(fileURLWithPath: "/nowhere/\(UUID().uuidString).png")), name: "图.png",
                    originalPath: originalPath, thumbnail: NSImage(size: CGSize(width: 200, height: 100)))
    }
}
