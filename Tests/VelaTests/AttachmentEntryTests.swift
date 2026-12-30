import AgentCore
import AppKit
import Foundation
import Memory
import SecretVault
import Session
import Testing
import TestTempRoot
import TestWaits
@testable import EventCore
@testable import Vela

/// 附件从输入入口到主 Agent:事件体、解附件、图转 JPEG、落库抹密钥时路径不动
@MainActor
@Suite("附件入口", .timeLimit(.minutes(5)))
struct AttachmentEntryTests {
    typealias Model = WorkerAgentPoolTests.Model

    private let root = TestTempRoot.url.appendingPathComponent("vela-attach-entry-\(UUID().uuidString)")

    private func png(_ name: String) throws -> InputAttachment {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let url = root.appendingPathComponent(name)
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: url)
        return InputAttachment(path: url.path, name: name, kind: .image)
    }

    @Test("打字带附件:图随话进请求;超过 8 张的与读不出的写明原因")
    func endToEnd() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = Model([WorkerAgentPoolTests.say("好")])
        let sessions = try AgentSessions(root: root.appendingPathComponent("sessions")) { _ in }
        let rig = await MainAgentNodeTests().makeRig(main: model, worker: Model([]), sessions: sessions)
        let entries = InputEntries(hub: rig.hub)
        entries.open()
        let missing = InputAttachment(path: root.path + "/没了.png", name: "没了.png", kind: .image)
        let images = try (1...8).map { try png("\($0).png") }
        entries.sendTyped("看看", attachments: [missing] + images)
        try await rig.until { !model.requests.isEmpty }
        let sent = model.requests[0].items.compactMap { item -> (String, [UserImage])? in
            if case .userWithImages(let text, let images) = item { (text, images) } else { nil }
        }
        let (text, carried) = try #require(sent.first)
        #expect(carried.count == 7)
        #expect(carried.allSatisfy { $0.jpeg?.starts(with: [0xFF, 0xD8]) == true })
        let lines = text.split(separator: "\n").map(String.init)
        #expect(lines.first { $0.contains("没了.png") }?.contains("画面没带上:") == true)
        #expect(lines.last == "- 图片 \(images[7].path)(画面没带上:一次最多带 8 张画面)")
    }

    @Test("事件体里的附件:只认绝对路径与认得的种类;不转图时不带画面")
    func decoding() async {
        let body = JSON.object(["attachments": .array([
            .object(["path": .string("/a/b.pdf"), "name": .string("b.pdf"), "kind": .string("file")]),
            .object(["path": .string("相对"), "name": .string("x"), "kind": .string("file")]),
            .object(["path": .string("/c"), "name": .string("c"), "kind": .string("别的")]),
            .string("不是对象"),
        ])])
        let decoded = MainAgentPort.attachments(in: body)
        #expect(decoded == [InputAttachment(path: "/a/b.pdf", name: "b.pdf", kind: .file)])
        #expect(MainAgentPort.attachments(in: .object([:])).isEmpty)
        let image = [InputAttachment(path: "/没有.png", name: "没有.png", kind: .image)]
        #expect(await MainAgentPort.prepared(image, converting: false)
            == [PreparedAttachment(attachment: image[0])])
    }

    @Test("落库抹密钥时附件路径原样,正文照抹")
    func storedPathsSurvive() throws {
        let store = EventStore.inMemory(textRedactor: SecretRedactor.redact, programFields: TaskRouteRules.programFields)
        let path = "/Users/a/aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY.png"
        let body = JSON.object([
            "text": .string("password=Hunter22abc"),
            "attachments": .array([.object(["path": .string(path), "name": .string("a.png"), "kind": .string("image")])]),
        ])
        let stamped = try #require(try store.append(SourceEvent(id: "a1", type: "input.typed", body: body),
                                                    source: "keyboard", hops: 0, rootSeq: nil, recordedAt: 1, targets: []))
        let read = try #require(try store.events(in: stamped.seq...stamped.seq).events.first)
        #expect(MainAgentPort.attachments(in: read.body).map(\.path) == [path])
        #expect(MainAgentPort.fields(read.body)["text"]?.contains("Hunter22abc") == false)
    }

    @Test("带图的话过换密钥那层:文字换引用,图原样")
    func maskingKeepsImages() async {
        let images = [UserImage(name: "a.jpg", jpeg: Data([1]))]
        let request = ModelRequest(system: "s", items: [.userWithImages("password=Hunter22abc", images)])
        let masked = await SecretMasker(vault: InMemoryVault()).mask(request)
        #expect(masked.items == [.userWithImages("password=⟦secret:1⟧", images)])
    }

    /// 手拼一份事件体附件(entry 有没有 origin 按参数给)
    private func entry(_ path: String, _ name: String, _ kind: String, origin: String? = nil) -> JSON {
        var object: [String: JSON] = ["path": .string(path), "name": .string(name), "kind": .string(kind)]
        if let origin { object["origin"] = .string(origin) }
        return .object(object)
    }

    @Test("指向的图与用户附件分开计数(ADR-0049 清账):用户附件截 10,指向图不占它的名额、超限的留行写明;旧记录没有 origin 照用户附件算")
    func pointingImagesCountedApart() async {
        let user = (1...4).map { InputAttachment(path: "/u/文件\($0).pdf", name: "文件\($0).pdf", kind: .file) }
        let pointing = (1...MainAgentPort.pointingImageLimit + 2).map {
            InputAttachment(path: "/p/指点\($0).jpg", name: "指点\($0).jpg", kind: .image, origin: InputAttachment.pointingOrigin)
        }
        let body = JSON.object(["attachments": .array(
            user.map { entry($0.path, $0.name, $0.kind.rawValue) }
                + pointing.map { entry($0.path, $0.name, $0.kind.rawValue, origin: InputAttachment.pointingOrigin) })])
        let decoded = MainAgentPort.attachments(in: body)
        // 4 件用户附件一件不少;指向的图一件不截地进备图那步(超限的在 prepared 里留行写明,不在这里没声没息地丢)
        #expect(decoded == user + pointing)
        // 用户附件自己超了照旧截 10,指向图不顶掉它
        let manyUser = (1...MainAgentPort.attachmentLimit + 3).map {
            entry("/u/\($0).pdf", "\($0).pdf", "file")
        }
        let withPointing = MainAgentPort.attachments(in: .object(["attachments": .array(
            manyUser + [entry("/p/指点1.jpg", "指点1.jpg", "image", origin: InputAttachment.pointingOrigin)])]))
        #expect(withPointing.count == MainAgentPort.attachmentLimit + 1)
        #expect(withPointing.last?.isPointing == true)
        // 没有 origin 字段的旧记录:照用户附件算(向后兼容)
        let legacy = MainAgentPort.attachments(in: .object(["attachments": .array([
            entry("/p/指点1.jpg", "指点1.jpg", "image"),
        ])]))
        #expect(legacy.map(\.isPointing) == [false])
        // 备图:4 件用户文件照列;指向图第 1–8 张带画面(一次最多 8 张画面的老账仍管指向图),
        // 第 9、10 张写「一次最多带 8 张画面」,超上限的第 11、12 张各留一行「一次最多带 10 处指向的图」
        let preparedList = await MainAgentPort.prepared(
            Array(user.prefix(4)) + pointing, converting: true,
            load: { _ in .jpeg(Data([0xFF, 0xD8, 0x01])) })
        #expect(preparedList.prefix(4).allSatisfy { $0.jpeg == nil && $0.problem == nil }) // 用户文件不占画面账
        let carried = preparedList.dropFirst(4)
        #expect(carried.prefix(8).allSatisfy { $0.jpeg != nil && $0.problem == nil })
        #expect(carried.dropFirst(8).prefix(2).allSatisfy { $0.problem == "画面没带上:一次最多带 8 张画面" })
        #expect(carried.dropFirst(10).allSatisfy {
            $0.problem == "画面没带上:一次最多带 \(MainAgentPort.pointingImageLimit) 处指向的图" && $0.jpeg == nil
        })
        #expect(preparedList.count == 4 + pointing.count) // 一件不少:超限的也有行
    }

    @Test("指向的图的 origin 记号落库原样:读回来照旧认得出是指向的图")
    func pointingOriginSurvivesStore() throws {
        let store = EventStore.inMemory(textRedactor: SecretRedactor.redact, programFields: TaskRouteRules.programFields)
        let body = JSON.object([
            "text": .string("看这块"),
            "attachments": .array([
                entry("/u/a.pdf", "a.pdf", "file"),
                entry("/p/指点1.jpg", "指点1.jpg", "image", origin: InputAttachment.pointingOrigin),
            ]),
        ])
        let stamped = try #require(try store.append(SourceEvent(id: "a1", type: "input.typed", body: body),
                                                    source: "keyboard", hops: 0, rootSeq: nil, recordedAt: 1, targets: []))
        let read = try #require(try store.events(in: stamped.seq...stamped.seq).events.first)
        let decoded = MainAgentPort.attachments(in: read.body)
        #expect(decoded.map(\.isPointing) == [false, true]) // 用户附件与指向的图,落库后还分得清
    }

    @Test("只有附件没打字:待发送行带附件,提示里不出空引号")
    func attachmentOnly() async {
        let feed = ChatFeed()
        let entries = InputEntries(hub: EventHub(store: .inMemory(), routes: BuiltinRoutes.table), feed: feed)
        let file = InputAttachment(path: "/a/b.pdf", name: "b.pdf", kind: .file)
        entries.sendTyped("", attachments: [file])
        #expect(feed.messages.map(\.kind) == [.user("", .text)])
        #expect(feed.messages.first?.attachments.map(\.file) == [file])
        #expect(InputEntries.display("", [file]) == "附件:b.pdf")
        #expect(InputEntries.display("看", [file]) == "看")
    }
}
