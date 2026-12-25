import CommonTools
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 解好的一张原图;动图另带一个按需出帧的
struct ViewerPicture: Sendable {
    let image: CGImage
    var animation: AnimatedFrames?
}

protocol ViewerImageLoading: Sendable {
    /// 原图;取不到或解不开就抛错。同一处可以反复要(重试 = 再要一次)
    func picture(from source: ViewerSource) async throws -> ViewerPicture
}

/// 动图逐帧现解:只留着压缩的字节,不把所有帧一次解进内存
actor AnimatedFrames {
    /// 帧间隔写成 0 的按浏览器的口径放慢,不空转
    private static let minimumSeconds = 0.02
    private static let fallbackSeconds = 0.1

    private let source: CGImageSource
    nonisolated let count: Int

    init?(data: Data) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.gif.identifier,
              CGImageSourceGetCount(source) > 1 else { return nil }
        self.source = source
        count = CGImageSourceGetCount(source)
    }

    /// 第几帧,以及它要停多久
    func frame(at index: Int) -> (image: CGImage, seconds: Double)? {
        // 在这里就解开,别拖到主线程画的时候;解完从来源里清掉,不把所有帧攒在内存里
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let image = CGImageSourceCreateImageAtIndex(source, index, options) else { return nil }
        defer { CGImageSourceRemoveCacheAtIndex(source, index) }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        let delay = gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double ?? gif?[kCGImagePropertyGIFDelayTime] as? Double ?? 0
        return (image, delay < Self.minimumSeconds ? Self.fallbackSeconds : delay)
    }
}

/// 读与解都在这里,不占主线程;方法里没有挂起点,所以挨个解(同 ThumbnailLoader)。翻走的在动手前就放弃
actor ViewerImageLoader: ViewerImageLoading {
    /// 显卡纹理的边长上限:超过它的图画不出来,缩到上限
    static let maximumPixels = 16_384
    /// 读进内存的字节上限
    static let maximumBytes = 512 * 1_024 * 1_024

    struct Unreadable: Error {}

    private let isTooLarge: @Sendable (Int, Int) -> Bool

    init(isTooLarge: @escaping @Sendable (Int, Int) -> Bool = { ImageFileLoader.isTooLarge(width: $0, height: $1) }) {
        self.isTooLarge = isTooLarge
    }

    func picture(from source: ViewerSource) async throws -> ViewerPicture {
        try Task.checkCancellation()
        switch source {
        case let .draft(url):
            return try picture(at: url)
        case let .sent(originalPath, stored, sentAt):
            // 显示的必须是当时发出去的画面:原文件改过(或说不清改没改)就用存下的那份
            if let originalPath, let sentAt,
               let original = try? picture(at: URL(fileURLWithPath: originalPath), unchangedSince: sentAt) {
                return original
            }
            return try picture(at: stored)
        }
    }

    private func picture(at url: URL, unchangedSince limit: Date? = nil) throws -> ViewerPicture {
        let data = try Self.bytes(of: url.resolvingSymlinksInPath(), unchangedSince: limit)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0 else {
            throw Unreadable()
        }
        let primary = CGImageSourceGetPrimaryImageIndex(source)
        if let size = ImageFileLoader.pixelSize(of: source), isTooLarge(size.width, size.height) { throw Unreadable() }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: Self.maximumPixels,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, primary, options as CFDictionary) else { throw Unreadable() }
        return ViewerPicture(image: image, animation: AnimatedFrames(data: data))
    }

    /// 只读普通文件:管道这类打开就会一直等到有人写。改没改、读哪些字节认的是同一个打开着的文件
    private static func bytes(of url: URL, unchangedSince limit: Date?) throws -> Data {
        // 不阻塞地开:管道也立刻返回,再靠 fstat 认出来
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK)
        guard descriptor >= 0 else { throw Unreadable() }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= maximumBytes else { throw Unreadable() }
        if let limit {
            let modified = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
            guard modified <= limit.timeIntervalSince1970 else { throw Unreadable() }
        }
        guard let data = try handle.readToEnd() else { throw Unreadable() }
        return data
    }
}
