import CommonTools
import Foundation
import ImageIO
import RemoteBridge

/// 正在收的一个文件:自己一个目录(0700),文件 0600,还没写第一个字节就打上隔离标记
final class PhoneUploadFile: RemoteAttachmentFile {
    enum Failure: Error { case notQuarantined }

    private let name: String
    private let store: AttachmentStore
    private let file: URL
    private let handle: FileHandle

    init(name: String, store: AttachmentStore) throws {
        self.name = name
        self.store = store
        let directory = try store.makeDirectory()
        file = directory.appendingPathComponent(name, isDirectory: false)
        // 已有同名的、是链接的都不开:只写自己刚建的
        let descriptor = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            rmdir(directory.path) // 刚建的、空的;名字怪的时候(比如空的)从文件倒推不出它
            throw error
        }
        handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try Self.quarantine(file)
        } catch {
            discard()
            throw error
        }
    }

    func write(_ chunk: Data) throws { try handle.write(contentsOf: chunk) }

    func finish() throws -> RemoteStoredAttachment {
        try handle.close()
        return RemoteStoredAttachment(file: file, name: name, isImage: Self.isPicture(file))
    }

    func discard() {
        try? handle.close()
        store.discard(file)
    }

    /// 从别处来的文件:在访达里打开时系统会提醒。没打上的不收
    static func quarantine(_ file: URL) throws {
        var file = file
        var values = URLResourceValues()
        values.quarantineProperties = [kLSQuarantineAgentNameKey as String: "Vela",
                                       kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String]
        try file.setResourceValues(values)
        guard isQuarantined(file) else { throw Failure.notQuarantined }
    }

    static func isQuarantined(_ file: URL) -> Bool { getxattr(file.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) > 0 }

    /// 按内容认,不看后缀;只读文件头里的宽高,不解码。PDF 打得开但没有像素宽高,不算图片
    static func isPicture(_ file: URL) -> Bool {
        CGImageSourceCreateWithURL(file as CFURL, nil).flatMap(ImageFileLoader.pixelSize) != nil
    }
}
