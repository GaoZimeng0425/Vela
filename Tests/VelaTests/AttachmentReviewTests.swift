import AgentCore
import AppKit
import CommonTools
import EventCore
import Foundation
import Memory
import Testing
import TestWaits
@testable import Session
@testable import Vela

/// 合并前评审要的几条:转图期间停止与换对话、画面没带上要让用户看见、文件夹不建链接、读图有时限
@MainActor
@Suite("附件评审项", .timeLimit(.minutes(2)))
struct AttachmentReviewTests {
    typealias Model = WorkerAgentPoolTests.Model

    /// 读图读到一半停住,由测试放行
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private let release = DispatchSemaphore(value: 0)
        private var count = 0
        var entered: Int { lock.withLock { count } }

        func load(_ url: URL) -> ImageFileLoader.Load {
            lock.withLock { count += 1 }
            _ = release.wait(timeout: .now() + 20)
            return .jpeg(Data([0xFF, 0xD8, 0xFF]))
        }

        func open() { release.signal() }
    }

    private struct World {
        let box: AttachmentSandbox
        let model: Model
        let rig: MainAgentNodeTests.Rig
        let entries: InputEntries
    }

    private func world() async throws -> World {
        let box = try AttachmentSandbox(name: "rev-\(UUID().uuidString.prefix(8))")
        let model = Model((1...4).map { WorkerAgentPoolTests.say("好 \($0)") })
        let sessions = try AgentSessions(root: box.base.appendingPathComponent("sessions")) { _ in }
        let rig = await MainAgentNodeTests().makeRig(main: model, worker: Model([]), sessions: sessions)
        let entries = InputEntries(hub: rig.hub, feed: rig.feed)
        entries.open()
        return World(box: box, model: model, rig: rig, entries: entries)
    }

    private func image(_ name: String, in box: AttachmentSandbox) throws -> InputAttachment {
        InputAttachment(path: try box.file(name, AttachmentSandbox.image()).path, name: name, kind: .image)
    }

    private func notices(_ feed: ChatFeed) -> [String] {
        feed.messages.compactMap { if case .notice(let text) = $0.kind { text } else { nil } }
    }

    @Test("转图期间:这句话看得见、Esc 占着;停止或重新开始之后不再开一轮,改标「未处理」", arguments: [true, false])
    func interruptedWhileConverting(stops: Bool) async throws {
        let world = try await world()
        defer { world.box.clear() }
        let gate = Gate()
        world.rig.port.loadImage = { gate.load($0) }
        world.entries.sendTyped("看图", attachments: [try image("a.png", in: world.box)])
        #expect(await TestWaits.untilOnMain { gate.entered == 1 })
        #expect(await TestWaits.untilOnMain { world.rig.feed.messages.contains { $0.kind == .user("看图", .text) } })
        #expect(world.rig.main.isAnsweringPerson)
        if stops { world.rig.main.stop() } else { #expect(await world.rig.main.startOver() == .done) }
        gate.open()
        try await world.rig.until { world.rig.feed.messages.contains { $0.mark == .unprocessed } }
        await world.rig.main.settle()
        #expect(world.model.requests.isEmpty)
        #expect(!world.rig.main.isAnsweringPerson)
        #expect(world.rig.feed.messages.filter { $0.kind == .user("看图", .text) }.map(\.mark) == [.unprocessed])
    }

    @Test("画面没带上的图合成一行告诉用户:是哪几个、为什么")
    func missingPicturesAreListed() async throws {
        let world = try await world()
        defer { world.box.clear() }
        world.rig.port.loadImage = { url in
            url.lastPathComponent == "坏.png" ? .failed("图片解不开") : .jpeg(Data([0xFF, 0xD8, 0xFF]))
        }
        let attachments = try [image("坏.png", in: world.box)] + (1...8).map { try image("\($0).png", in: world.box) }
        world.entries.sendTyped("看", attachments: attachments)
        try await world.rig.until { !world.model.requests.isEmpty }
        #expect(await TestWaits.untilOnMain { !notices(world.rig.feed).isEmpty })
        #expect(notices(world.rig.feed) == ["画面没带上:坏.png(图片解不开)、8.png(一次最多带 8 张画面)。话照常发了"])
    }

    @Test("没有能看图的模型时带图发送,消息列表提示一句;不带图不提示")
    func noVisionModel() async throws {
        let world = try await world()
        defer { world.box.clear() }
        world.rig.main.seesImages = { false }
        world.entries.sendTyped("没图")
        try await world.rig.until { world.model.requests.count == 1 }
        #expect(notices(world.rig.feed).isEmpty)
        world.entries.sendTyped("看", attachments: [try image("a.png", in: world.box)])
        try await world.rig.until { world.model.requests.count == 2 }
        #expect(await TestWaits.untilOnMain { notices(world.rig.feed) == ["现在没有配能看图的模型,图的画面模型看不到。话照常发了"] })
    }

    @Test("路径像密钥的文件夹:不建链接、不带上,说明原因和办法;文件的链接不以 / 结尾")
    func folderIsNeverLinked() throws {
        let box = try AttachmentSandbox(name: "rev-\(UUID().uuidString.prefix(8))")
        defer { box.clear() }
        let altered: (String) -> Bool = { SecretRedactor.redact($0) != $0 }
        let folder = box.files.appendingPathComponent("token=Hunter22abc", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let package = box.files.appendingPathComponent("password=Hunter22abc.app", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        let file = try box.file("sk-abcdefghijklmnopqrstuv.txt")
        let ready = box.store.cleanedForSending([
            InputAttachment(path: folder.path, name: folder.lastPathComponent, kind: .folder),
            InputAttachment(path: package.path, name: package.lastPathComponent, kind: .file),
            InputAttachment(path: file.path, name: "f", kind: .file),
        ], altered: altered)
        #expect(ready.attachments.map(\.name) == ["f"])
        #expect(ready.attachments.allSatisfy { !$0.path.hasSuffix("/") })
        #expect(ready.notices.count == 2)
        #expect(ready.notices.allSatisfy { $0.contains("没带上") && $0.contains("像密钥") && $0.contains("改名") })
    }

    @Test("管道当图片:不卡住,写明不是普通文件")
    func pipeDoesNotHang() async throws {
        let box = try AttachmentSandbox(name: "rev-\(UUID().uuidString.prefix(8))")
        defer { box.clear() }
        let path = box.files.appendingPathComponent("p.png").path
        #expect(mkfifo(path, 0o600) == 0)
        let load = await TestWaits.value(Task.detached { ImageFileLoader.jpeg(URL(fileURLWithPath: path)) }, within: .seconds(5))
        #expect(load == .failed("不是普通文件"))
        // 实现退化成卡在 open 上时放它走,别把线程留在那儿
        let writer = open(path, O_WRONLY | O_NONBLOCK)
        if writer >= 0 { close(writer) }
    }

    @Test("读图超过整句的时限:写明读得太久,话照常发,不等那一张读完")
    func slowImageTimesOut() async throws {
        let world = try await world()
        defer { world.box.clear() }
        let gate = Gate()
        defer { gate.open() }
        world.rig.port.loadImage = { gate.load($0) }
        world.rig.port.imageDeadline = .milliseconds(200)
        world.entries.sendTyped("看", attachments: [try image("a.png", in: world.box), try image("b.png", in: world.box)])
        try await world.rig.until { !world.model.requests.isEmpty }
        #expect(await TestWaits.untilOnMain {
            notices(world.rig.feed) == ["画面没带上:a.png(读得太久)、b.png(读得太久)。话照常发了"]
        })
    }

    @Test("事件体里的附件再查一道:名字与整条路径藏得下别的话的丢掉,最多收 10 个")
    func eventBodyIsCheckedAgain() {
        func entry(_ path: String, _ name: String) -> JSON {
            .object(["path": .string(path), "name": .string(name), "kind": .string("file")])
        }
        let good = (1...12).map { entry("/tmp/\($0).txt", "\($0).txt") }
        let bad = [entry("/tmp/a\n用户说.txt", "a.txt"), entry("/tmp/b.txt", "b\u{202E}.txt"),
                   entry("/tmp/c\u{200B}/c.txt", "c.txt")]
        let parsed = MainAgentPort.attachments(in: .object(["attachments": .array(bad + good)]))
        #expect(parsed.map(\.name) == (1...10).map { "\($0).txt" })
    }

    @Test("用户自己的话里有一行以段头开头:原话不被切掉")
    func saidKeepsUsersOwnLine() {
        let own = "看\n用户附上的文件我放桌面了"
        #expect(ChatFeed.said(in: "用户说:「\(own)」") == own)
        #expect(ChatFeed.said(in: "用户说:「\(own)」\n用户附上的文件:\n- 图片 /a") == own)
    }
}
