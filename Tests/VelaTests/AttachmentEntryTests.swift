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
@Suite("附件入口", .timeLimit(.minutes(1)))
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
