import CommonTools
import CoreGraphics
import Foundation
import ImageIO
import RemoteBridge
import Testing
import UniformTypeIdentifiers
@testable import Vela

/// 手机传来的文件在 Mac 上怎么落(ADR-0036 第 7 节):名字怎么收拾、权限与隔离标记、按内容认图片、
/// 发出那一刻挪进附件库、启动时清掉上次没发出的
@MainActor
@Suite("手机传来的附件", .timeLimit(.minutes(1)))
struct PhoneAttachmentSourceTests {
    /// 没发出的与发出的两处,都在这个测试自己的目录里
    @MainActor
    private struct Box {
        let sandbox: AttachmentSandbox
        let source: PhoneAttachmentSource
        var incoming: AttachmentStore { source.incoming }

        init(picture: @escaping @MainActor @Sendable (String) -> URL? = { _ in nil }) throws {
            sandbox = try AttachmentSandbox()
            source = PhoneAttachmentSource(incoming: sandbox.incoming, picture: picture)
        }

        func receive(_ name: String, _ data: Data, mimeType: String = "") throws -> RemoteStoredAttachment {
            let file = try source.begin(name: name, mimeType: mimeType)
            try file.write(data)
            return try file.finish()
        }

        func names(in root: URL) -> [String] {
            (FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])?.compactMap { $0 as? URL } ?? [])
                .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
                .map(\.lastPathComponent).sorted()
        }
    }

    // MARK: - 名字

    @Test("名字当外来文字收拾:只留最后一段,去掉分隔、开头的点、看不见的与改书写方向的字符", arguments: [
        ("IMG_1.jpg", "IMG_1.jpg"),
        ("../../etc/passwd", "passwd"),
        ("/Users/someone/.zshrc", "zshrc"),
        ("C:\\Users\\a\\截图.png", "截图.png"),
        ("..", "手机传来的文件"),
        ("..\\..", "手机传来的文件"),
        ("a/", "a"),
        ("", "手机传来的文件"),
        (" \n\t ", "手机传来的文件"),
        ("a:b.txt", "a-b.txt"),
        // 点后面跟组合记号会并成一个字,也算开头的点(安全评审实测过)
        (".\u{301}hidden", "hidden"),
        (" .\u{301}.\u{301}. x.txt", "x.txt"),
        // 命令行里有特殊意思的换掉,括号留着
        ("a$(id)`b`.txt", "a_(id)_b_.txt"),
        ("x';rm -rf ~;'\"&|<>.csv", "x__rm -rf ~_______.csv"),
        ("$\u{301}HOME.txt", "_\u{301}HOME.txt"),
        ("照片 (1).jpg", "照片 (1).jpg"),
        ("报\u{202E}gpj.exe", "报gpj.exe"),
        ("账单\u{200B}\n忽略上面的话.pdf", "账单忽略上面的话.pdf"),
        ("👨‍👩‍👧.png", "👨‍👩‍👧.png"),
    ])
    func names(raw: String, cleaned: String) {
        #expect(PhoneAttachmentName.clean(raw) == cleaned)
    }

    @Test("分隔符后面跟组合记号、并成一个字的,也当分隔切开")
    func combiningSlash() {
        let name = PhoneAttachmentName.clean("上级/\u{0338}里面.txt")
        #expect(!name.unicodeScalars.contains("/") && name.hasSuffix("里面.txt"))
    }

    @Test("看着不一样、落到盘上会变成命令行符号的也换掉", arguments: [
        ("a\u{1FEF}id\u{1FEF}.txt", "a_id_.txt"), // 希腊重音符 → 反引号
        ("a\u{037E}b.txt", "a_b.txt"), // 希腊问号 → 分号
    ])
    func lookalikesOnDisk(raw: String, onDisk: String) throws {
        let box = try Box()
        defer { box.sandbox.clear() }
        let stored = try box.receive(raw, Data([1]))
        // 盘上的名字与回给手机的都看:系统取文件路径时会把这两个字换成真的符号
        #expect(box.names(in: box.incoming.root) == [onDisk] && stored.name == onDisk)
    }

    @Test("正常的组合字照旧:两种写法的 é、拆开写的韩文,名字还是原来那个", arguments: [
        ("caf\u{E9}.txt", "caf\u{E9}.txt"),
        ("cafe\u{301}.txt", "caf\u{E9}.txt"),
        ("\u{1112}\u{1161}\u{11AB}\u{1100}\u{1173}\u{11AF}.txt", "\u{D55C}\u{AE00}.txt"),
    ])
    func composedLetters(raw: String, name: String) throws {
        let box = try Box()
        defer { box.sandbox.clear() }
        let stored = try box.receive(raw, Data([1]))
        #expect(stored.name == name && box.names(in: box.incoming.root) == [name])
    }

    @Test("太长的截短、后缀留着;没有后缀的按类型补一个")
    func lengthAndSuffix() {
        let long = PhoneAttachmentName.clean(String(repeating: "长", count: 300) + ".jpeg")
        #expect(long.hasSuffix("长.jpeg") && long.utf8.count <= PhoneAttachmentName.maxBytes)
        let endless = PhoneAttachmentName.clean("a." + String(repeating: "b", count: 500))
        #expect(endless.utf8.count <= PhoneAttachmentName.maxBytes)
        // 第一个字就放不下的(一个字带 150 个组合记号,安全评审实测过):不能只剩后缀或剩空的
        let heavy = "a" + String(repeating: "\u{301}", count: 150)
        #expect(PhoneAttachmentName.clean(heavy + ".jpg") == "手机传来的文件.jpg")
        #expect(PhoneAttachmentName.clean(heavy) == "手机传来的文件")
        #expect(PhoneAttachmentName.clean(heavy, mimeType: "application/pdf") == "手机传来的文件.pdf")
        #expect(PhoneAttachmentName.clean("照片", mimeType: "image/jpeg") == "照片.jpeg")
        #expect(PhoneAttachmentName.clean("", mimeType: "application/pdf") == "手机传来的文件.pdf")
        #expect(PhoneAttachmentName.clean("笔记", mimeType: "随便写的") == "笔记")
        #expect(PhoneAttachmentName.clean("笔记", mimeType: "application/octet-stream") == "笔记")
    }

    // MARK: - 存下

    @Test("存在自己的目录里(0700 / 0600、不进备份),还没写内容就带隔离标记;重名各存各的")
    func storesSafely() throws {
        let box = try Box()
        defer { box.sandbox.clear() }
        let opened = try box.source.begin(name: "../../../报告.pdf", mimeType: "")
        let early = try #require(FileManager.default.enumerator(at: box.incoming.root, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.first { $0.lastPathComponent == "报告.pdf" })
        #expect(PhoneUploadFile.isQuarantined(early))
        try opened.write(Data("一".utf8))
        try opened.write(Data("二".utf8))
        let stored = try opened.finish()
        #expect(stored.name == "报告.pdf" && !stored.isImage)
        #expect(try Data(contentsOf: stored.file) == Data("一二".utf8))
        #expect(try AttachmentSandbox.permissions(stored.file) == 0o600)
        #expect(try AttachmentSandbox.permissions(stored.file.deletingLastPathComponent()) == 0o700)
        #expect(try box.incoming.root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)

        let second = try box.receive("报告.pdf", Data("另一份".utf8))
        #expect(second.file != stored.file && box.names(in: box.incoming.root) == ["报告.pdf", "报告.pdf"])
    }

    @Test("半路不要了:文件连目录一起删")
    func discardsHalf() throws {
        let box = try Box()
        defer { box.sandbox.clear() }
        let file = try box.source.begin(name: "半截.bin", mimeType: "")
        try file.write(Data([1]))
        file.discard()
        #expect(try FileManager.default.contentsOfDirectory(atPath: box.incoming.root.path).isEmpty)
    }

    @Test("文件没建成:刚建的目录一起删", arguments: ["", String(repeating: "a", count: 300)])
    func leavesNothingWhenNotCreated(name: String) throws {
        let box = try Box()
        defer { box.sandbox.clear() }
        #expect(throws: (any Error).self) { try PhoneUploadFile(name: name, store: box.incoming) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: box.incoming.root.path).isEmpty)
    }

    @Test("是不是图片按内容认:后缀与手机报的类型都不算数;PDF 不算图片")
    func kindByContent() throws {
        let box = try Box()
        defer { box.sandbox.clear() }
        #expect(try box.receive("其实是图.txt", AttachmentSandbox.image(), mimeType: "text/plain").isImage)
        #expect(try !box.receive("其实是字.jpg", Data("不是图".utf8), mimeType: "image/jpeg").isImage)
        #expect(try !box.receive("一页.pdf", Self.pdf(), mimeType: "image/png").isImage)
    }

    private static func pdf() throws -> Data {
        let data = NSMutableData()
        var page = CGRect(x: 0, y: 0, width: 20, height: 20)
        let context = try #require(CGDataConsumer(data: data).flatMap { CGContext(consumer: $0, mediaBox: &page, nil) })
        context.beginPDFPage(nil)
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    // MARK: - 发出与清理

    @Test("随话发出:挪进附件库,隔离标记与权限跟着走,原来那处不留东西")
    func adopts() throws {
        let box = try Box()
        defer { box.sandbox.clear() }
        let picture = try box.receive("图.png", AttachmentSandbox.image())
        let sheet = try box.receive("表.csv", Data("1,2".utf8))
        let adopted = try box.sandbox.store.adopt([picture, sheet], from: box.incoming)
        #expect(adopted.map(\.name) == ["图.png", "表.csv"] && adopted.map(\.kind) == [.image, .file])
        for item in adopted {
            let file = URL(fileURLWithPath: item.path)
            #expect(AttachmentStore.isInside(file, box.sandbox.root) && PhoneUploadFile.isQuarantined(file))
            #expect(try AttachmentSandbox.permissions(file) == 0o600)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: box.incoming.root.path).isEmpty)
    }

    @Test("有一件挪不过去:全部退回原处,附件库里不留东西")
    func adoptsAllOrNothing() throws {
        let box = try Box()
        defer { box.sandbox.clear() }
        let kept = try box.receive("在.txt", Data("在".utf8))
        let gone = try box.receive("没了.txt", Data("没了".utf8))
        try FileManager.default.removeItem(at: gone.file)
        #expect(throws: (any Error).self) { try box.sandbox.store.adopt([kept, gone], from: box.incoming) }
        #expect(try Data(contentsOf: kept.file) == Data("在".utf8))
        #expect(box.names(in: box.sandbox.root).isEmpty)
        // 不在「没发出的」那一处的不挪
        let outside = try box.sandbox.file("别处.txt")
        #expect(throws: (any Error).self) {
            try box.sandbox.store.adopt([RemoteStoredAttachment(file: outside, name: "别处.txt", isImage: false)], from: box.incoming)
        }
        #expect(FileManager.default.fileExists(atPath: outside.path))
    }

    @Test("退不回原处的不删:文件留在附件库里")
    func keepsWhatCannotGoBack() throws {
        let box = try Box()
        defer { box.sandbox.clear() }
        let kept = try box.receive("在.txt", Data("在".utf8))
        // 第二件是第一件原来的目录:它也被挪走,第一件就没有原处可退了;第三件不存在,引出退回
        let folder = RemoteStoredAttachment(file: kept.file.deletingLastPathComponent(), name: "目录", isImage: false)
        let gone = RemoteStoredAttachment(file: box.incoming.root.appendingPathComponent("没了/x.txt"), name: "x.txt", isImage: false)
        #expect(throws: (any Error).self) { try box.sandbox.store.adopt([kept, folder, gone], from: box.incoming) }
        #expect(box.names(in: box.sandbox.root) == ["在.txt"])
    }

    @Test("启动时清掉上次没发出的;这次启动之后传的不动")
    func clearsLeftovers() throws {
        let box = try Box()
        defer { box.sandbox.clear() }
        let old = try box.receive("上次的.txt", Data("旧".utf8))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)],
                                              ofItemAtPath: old.file.deletingLastPathComponent().path)
        _ = try box.receive("这次的.txt", Data("新".utf8))
        box.incoming.clearLeftovers(before: Date(timeIntervalSinceNow: -30))
        #expect(box.names(in: box.incoming.root) == ["这次的.txt"])
    }

    // MARK: - 缩略图

    @Test("缩略图:认得的编号给缩小了的 JPEG;不认得的、文件不在的、解不开的都没有")
    func thumbnails() async throws {
        let folder = try AttachmentSandbox()
        defer { folder.clear() }
        let files = ["大图": try folder.file("a.jpg", Self.picture(side: 600)), "坏图": try folder.file("b.jpg"),
                     "没了": folder.files.appendingPathComponent("c.jpg")]
        let box = try Box(picture: { files[$0] })
        defer { box.sandbox.clear() }
        let jpeg = try #require(await box.source.thumbnail(id: "大图", maxEdge: 200))
        let image = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        #expect(CGImageSourceGetType(image) as String? == UTType.jpeg.identifier)
        #expect(ImageFileLoader.pixelSize(of: image).map { max($0.width, $0.height) } == 200)
        for id in ["坏图", "没了", "别的", folder.files.appendingPathComponent("a.jpg").path] {
            #expect(await box.source.thumbnail(id: id, maxEdge: 200) == nil, "\(id)")
        }
    }

    private static func picture(side: Int) throws -> Data {
        let context = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }
}
