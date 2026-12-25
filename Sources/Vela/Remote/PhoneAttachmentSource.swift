import CryptoKit
import Foundation
import ImageIO
import RemoteBridge
import Session
import UniformTypeIdentifiers

/// 手机传来的附件在 Mac 上怎么放、缩略图从哪来(ADR-0036 第 7 节)。
/// 没发出的在 `incoming`,随话发出那一刻挪进对话窗口的附件库(`AttachmentStore.adopt`)——所以启动时把前一处清空就是全部善后
struct PhoneAttachmentSource: RemoteAttachmentSource {
    let incoming: AttachmentStore
    /// 缩略图编号 → 会话目录里存下的那份 JPEG;只认此刻对话列表里的行带的
    let picture: @MainActor @Sendable (String) -> URL?
    var loader = ThumbnailLoader.shared

    func begin(name: String, mimeType: String) throws -> any RemoteAttachmentFile {
        try PhoneUploadFile(name: PhoneAttachmentName.clean(name, mimeType: mimeType), store: incoming)
    }

    func remove(_ stored: RemoteStoredAttachment) { incoming.discard(stored.file) }

    // MARK: - 缩略图

    /// 回的 JPEG 最大多少
    static let maxJPEGBytes = 2 * 1_024 * 1_024

    func thumbnail(id: String, maxEdge: Int) async -> Data? {
        guard let url = await picture(id), let image = await loader.thumbnail(of: url, maxPixel: maxEdge) else { return nil }
        // 画面特别碎的,压狠一点再试一次
        return [0.8, 0.5].lazy.compactMap { Self.jpeg(image, quality: $0) }.first { $0.count <= Self.maxJPEGBytes }
    }

    /// 缩略图的编号:由哪场对话、哪张图算出来,重启不变(手机据此长期缓存),也看不出文件名
    static func thumbnailID(session: String, image: String) -> String {
        SHA256.hash(data: Data("\(session)/\(image)".utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private static func jpeg(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}

extension AttachmentStore {
    /// 手机传来、还没随话发出的
    static let phoneIncoming = AttachmentStore(root: VelaHome.url("attachments-incoming"), temporaryRoots: [])

    /// 上次没发出的全部清掉。`before` 之后建的不动:清的时候可能已经有手机在传
    func clearLeftovers(before: Date) { prune(keepingDays: 0, now: before) }

    /// 随话发出:把 `other` 里的几件挪进来,各占一个新目录。要么全挪成,要么一件不动:挪过来的退回原处再抛
    func adopt(_ items: [RemoteStoredAttachment], from other: AttachmentStore) throws -> [InputAttachment] {
        let files = items.map(\.file)
        let manager = FileManager.default
        var moved: [(from: URL, to: URL)] = []
        do {
            for file in files {
                guard Self.isInside(file, other.root) else { throw Failure.outside }
                let target = try makeDirectory().appendingPathComponent(file.lastPathComponent, isDirectory: false)
                do {
                    try manager.moveItem(at: file, to: target)
                } catch {
                    discard(target)
                    throw error
                }
                moved.append((file, target))
            }
        } catch {
            for (from, to) in moved {
                // 退不回去的留在这里,到保留期再清:这时候删,文件就没了
                guard (try? manager.moveItem(at: to, to: from)) != nil else { continue }
                discard(to) // 只剩空目录
            }
            throw error
        }
        files.forEach(other.discard) // 只剩空目录
        return zip(items, moved).map { item, move in
            InputAttachment(path: move.to.path, name: item.name, kind: item.isImage ? .image : .file)
        }
    }
}
