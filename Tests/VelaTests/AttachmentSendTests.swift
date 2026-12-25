import AgentCore
import AppKit
import Foundation
import Memory
import Session
import Testing
import TestWaits
@testable import EventCore
@testable import Vela

/// 路径里有像密钥的串:发出前换一条名字干净的链接;附件目录不进备份;气泡的附件从消息里来
@MainActor
@Suite("附件发出前", .timeLimit(.minutes(1)))
struct AttachmentCleaningTests {
    private static let low = "aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY.png"
    private static let high = "sk-abcdefghijklmnopqrstuv.txt"
    private static let altered: @Sendable (String) -> Bool = { SecretRedactor.redact($0) != $0 }

    private func attachment(_ url: URL, _ kind: InputAttachment.Kind = .file) -> InputAttachment {
        InputAttachment(path: url.path, name: url.lastPathComponent, kind: kind)
    }

    @Test("两档样例都换成链接:留扩展名、指向原文件、清理后原文件还在;普通路径原样")
    func secretLookingPathsAreLinked() throws {
        let box = try plainBox()
        defer { box.clear() }
        let store = box.store
        for name in [Self.low, Self.high] {
            let original = try box.file(name, Data(name.utf8))
            let cleaned = try store.cleaned(attachment(original), altered: Self.altered)
            #expect(!Self.altered(cleaned.path))
            #expect(cleaned.name == name)
            #expect(cleaned.path.hasPrefix(box.root.path))
            #expect((cleaned.path as NSString).pathExtension == (name as NSString).pathExtension)
            #expect(try Data(contentsOf: URL(fileURLWithPath: cleaned.path)) == Data(name.utf8))
            store.prune(keepingDays: 0, now: Date().addingTimeInterval(86_400))
            #expect(!FileManager.default.fileExists(atPath: cleaned.path))
            #expect(try Data(contentsOf: original) == Data(name.utf8))
        }
        let plain = attachment(try box.file("周报.txt"))
        #expect(try store.cleaned(plain, altered: Self.altered) == plain)
    }

    @Test("文件夹的链接末尾带 /")
    func directoryLink() throws {
        let box = try plainBox()
        defer { box.clear() }
        let folder = box.files.appendingPathComponent("token=Hunter22abc", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let cleaned = try box.store.cleaned(attachment(folder, .folder), altered: Self.altered)
        #expect(cleaned.path.hasSuffix("/") && !Self.altered(cleaned.path))
    }

    @Test("链接建不出来:照原样发,并说哪个附件可能打不开;别的不受影响")
    func linkFailure() throws {
        let box = try plainBox()
        defer { box.clear() }
        try Data().write(to: box.root) // 根的位置是一个文件:目录建不出来
        let secret = attachment(try box.file(Self.low))
        let plain = attachment(try box.file("周报.txt"))
        let ready = box.store.cleanedForSending([secret, plain], altered: Self.altered)
        #expect(ready.attachments == [secret, plain])
        #expect(ready.notices.count == 1)
        #expect(ready.notices.first?.contains(Self.low) == true)
    }

    @Test("附件根目录不进 Time Machine 备份")
    func excludedFromBackup() throws {
        let box = try plainBox()
        defer { box.clear() }
        _ = try box.store.makeDirectory()
        let values = try URL(fileURLWithPath: box.root.path).resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)
    }

    @Test("气泡的附件:缩略图只用会话目录里存下的那份,原路径照给")
    func bubbleDisplay() {
        let file = InputAttachment(path: "/a/b.png", name: "b.png", kind: .image)
        let stored = URL(fileURLWithPath: "/s/event-1-1.jpg")
        let shown = MessageAttachmentDisplay(ChatAttachment(file: file, image: "event-1-1.jpg")) { _ in stored }
        #expect(shown == MessageAttachmentDisplay(name: "b.png", isImage: true, thumbnail: stored, originalPath: "/a/b.png"))
        let unsent = MessageAttachmentDisplay(ChatAttachment(file: file, image: nil)) { _ in stored }
        #expect(unsent.thumbnail == nil)
    }
}

/// 沙箱目录名要短:整个 UUID 的目录名会被抹密钥规则当成密钥
@MainActor
private func plainBox() throws -> AttachmentSandbox {
    try AttachmentSandbox(name: "att-\(UUID().uuidString.prefix(8))")
}

/// 从对话窗口的输入框发带附件的话,一路走到主 Agent 的请求
@MainActor
@Suite("附件从输入框到主 Agent", .serialized, .windowTurn, .timeLimit(.minutes(3)))
struct AttachmentSendTests {
    typealias Model = WorkerAgentPoolTests.Model

    private static func users(_ request: ModelRequest) -> [(text: String, images: [UserImage])] {
        request.items.compactMap { item in
            switch item {
            case .user(let text): (text, [])
            case .userWithImages(let text, let images): (text, images)
            default: nil
            }
        }
    }

    /// 沙箱里的一套:主 Agent、入口、对话窗口;发送键走与组装根同一个函数
    private func run(_ body: @MainActor (AttachmentSandbox, Model, MainAgentNodeTests.Rig, ChatWindowApprovalProbe) async throws -> Void)
        async throws {
        let box = try plainBox()
        defer { box.clear() }
        let model = Model((1...6).map { WorkerAgentPoolTests.say("好 \($0)") })
        let redact: @Sendable (String) -> String = { SecretRedactor.redact($0) }
        let sessions = try AgentSessions(root: box.base.appendingPathComponent("sessions"), warnings: { _ in }, textRedactor: redact)
        let rig = await MainAgentNodeTests().makeRig(
            main: model, worker: Model([]),
            store: EventStore.inMemory(textRedactor: redact, programFields: TaskRouteRules.programFields), sessions: sessions)
        let entries = InputEntries(hub: rig.hub, feed: rig.feed)
        entries.open()
        let store = box.store
        try await ChatWindowApprovalProbe.run(feed: rig.feed, onSend: { text, attachments in
            entries.sendTyped(text, attachments: attachments, store: store, altered: { redact($0) != $0 })
        }, { probe in
            await probe.settles { probe.inputView != nil }
            try await body(box, model, rig, probe)
        })
    }

    /// 输入框里敲字、加附件、回车
    private func type(_ text: String, _ files: [URL], in probe: ChatWindowApprovalProbe) async throws {
        let input = probe.controller.input
        await TestWaits.value(input.add(files.map { .file($0) }), within: .seconds(20))
        input.draft = text
        let view = try #require(probe.inputView)
        probe.window.makeFirstResponder(view)
        view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
    }

    @Test("字加图加文件、只有附件:图进请求、路径进正文、气泡有附件")
    func textAndAttachments() async throws {
        try await run { box, model, rig, probe in
            let picture = try box.file("图.png", AttachmentSandbox.image())
            let document = try box.file("合同.pdf")
            try await type("看看", [picture, document], in: probe)
            try await rig.until { model.requests.count == 1 }
            let first = try #require(Self.users(model.requests[0]).last)
            #expect(first.text.contains("用户说:「看看」\n用户附上的文件:\n- 图片 \(picture.path)\n- 文件 \(document.path)"))
            #expect(first.images.count == 1 && first.images.first?.jpeg != nil)
            #expect(await probe.settles { probe.item("附件 图.png") != nil && probe.item("附件 合同.pdf") != nil })

            try await type("", [document], in: probe)
            try await rig.until { model.requests.count == 2 }
            #expect(Self.users(model.requests[1]).last?.text.contains("用户说:「」\n用户附上的文件:\n- 文件 \(document.path)") == true)
            let bubbles = rig.feed.messages.filter { !$0.attachments.isEmpty }
            #expect(bubbles.map { $0.attachments.map(\.file.name) } == [["图.png", "合同.pdf"], ["合同.pdf"]])
            #expect(bubbles.last?.kind == .user("", .text))
        }
    }

    @Test("路径里有像密钥的串、连发两句:次序不乱,落库后那条路径仍打得开原文件")
    func secretPathAndOrder() async throws {
        try await run { box, model, rig, probe in
            let secret = try box.file("sk-abcdefghijklmnopqrstuv.png", AttachmentSandbox.image())
            try await type("第一句", [secret], in: probe)
            try await type("第二句", [], in: probe)
            try await rig.until { model.requests.last.map { Self.users($0).count == 2 } == true }
            let said = Self.users(try #require(model.requests.last))
            #expect(said[0].text.contains("第一句") && said[1].text.contains("第二句"))
            #expect(said[0].images.first?.jpeg != nil)
            let line = try #require(said[0].text.split(separator: "\n").last)
            let path = String(line.dropFirst("- 图片 ".count))
            #expect(path.hasPrefix(box.root.path))
            #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data(contentsOf: secret))
            await rig.main.flush()
            let attachments = rig.feed.messages.flatMap(\.attachments)
            #expect(attachments.map(\.file.path) == [path])
            let logged = try rig.store.events(ofType: "input.typed").events.first.map { MainAgentPort.attachments(in: $0.body) }
            #expect(logged?.map(\.path) == [path])
        }
    }
}
