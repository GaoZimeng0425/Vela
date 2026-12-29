import AppKit
import CommonTools
import EventCore
import Foundation
import Testing
import TestWaits
@testable import Session
@testable import Vela

/// 话还在备料(转图)时按停止、换对话:停止连排在后面的一起放弃;换对话不丢话
@MainActor
@Suite("附件备料中被打断", .timeLimit(.minutes(2)))
struct AttachmentInterruptTests {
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
        let gate = Gate()

        @MainActor var rows: [String] {
            rig.feed.messages.compactMap { message in
                guard case .user(let text, _) = message.kind else { return nil }
                return text + (message.mark.map { "(\($0))" } ?? "")
            }
        }

        var recorded: Int { (try? rig.store.events(ofType: "input.typed").events.count) ?? 0 }
    }

    private func world() async throws -> World {
        let box = try AttachmentSandbox(name: "int-\(UUID().uuidString.prefix(8))")
        let model = Model((1...4).map { WorkerAgentPoolTests.say("好 \($0)") })
        let sessions = try AgentSessions(root: box.base.appendingPathComponent("sessions")) { _ in }
        let rig = await MainAgentNodeTests().makeRig(main: model, worker: Model([]), sessions: sessions)
        let entries = InputEntries(hub: rig.hub, feed: rig.feed)
        entries.open()
        let world = World(box: box, model: model, rig: rig, entries: entries)
        rig.port.loadImage = { [gate = world.gate] in gate.load($0) }
        return world
    }

    private func sendPicture(_ world: World) async throws {
        let path = try world.box.file("a.png", AttachmentSandbox.image()).path
        world.entries.sendTyped("看图", attachments: [InputAttachment(path: path, name: "a.png", kind: .image)])
        #expect(await TestWaits.untilOnMain { world.gate.entered == 1 })
        #expect(await TestWaits.untilOnMain { world.rows == ["看图(pending)"] })
        #expect(world.rig.main.isAnsweringPerson)
    }

    @Test("停止:备料中的那行当场改标「未处理」、让出 Esc;排在后面的那句一起放弃;之后再发照常")
    func stopDropsQueuedWords() async throws {
        let world = try await world()
        defer { world.box.clear() }
        try await sendPicture(world)
        world.entries.typed("后一句")
        #expect(await TestWaits.untilOnMain { world.recorded == 2 })
        world.rig.main.stop()
        #expect(world.rows == ["看图(unprocessed)"])
        #expect(!world.rig.main.isAnsweringPerson)
        world.gate.open()
        #expect(await TestWaits.untilOnMain { world.rows == ["看图(unprocessed)", "后一句(unprocessed)"] })
        await world.rig.main.settle()
        #expect(world.model.requests.isEmpty)
        world.entries.typed("再说一句")
        try await world.rig.until { world.model.requests.count == 1 }
        #expect(!String(describing: world.model.requests[0].items).contains("后一句"))
    }

    enum Switch: String, CaseIterable { case startOver, resume, resumeMissing }

    @Test("换对话不丢备料中的话:仍以「待处理」显示,转完进当前这场", arguments: Switch.allCases)
    func switchingKeepsWords(how: Switch) async throws {
        let world = try await world()
        defer { world.box.clear() }
        world.entries.typed("旧话")
        try await world.rig.until { world.model.requests.count == 1 }
        await world.rig.main.settle()
        let old = try #require(world.rig.main.session).id
        if how == .resume { #expect(await world.rig.main.startOver() == .done) }
        let before = world.rows
        let path = try world.box.file("a.png", AttachmentSandbox.image()).path
        world.entries.sendTyped("看图", attachments: [InputAttachment(path: path, name: "a.png", kind: .image)])
        #expect(await TestWaits.untilOnMain { world.gate.entered == 1 && world.rows == before + ["看图(pending)"] })
        switch how {
        case .startOver: #expect(await world.rig.main.startOver() == .done)
        case .resume: #expect(await world.rig.main.resume(old) == .done)
        case .resumeMissing: #expect(await world.rig.main.resume("没有这场") == .notFound)
        }
        #expect(world.rows.last == "看图(pending)" && world.rows.filter { $0.hasPrefix("看图") }.count == 1)
        #expect(world.rig.main.isAnsweringPerson)
        world.gate.open()
        try await world.rig.until { world.model.requests.count == 2 }
        await world.rig.main.settle()
        #expect(world.rows.filter { $0.hasPrefix("看图") } == ["看图"])
        guard case .userWithImages? = world.model.requests[1].items.last else {
            Issue.record("这句应当带图进请求")
            return
        }
    }

    @Test("读图超时:链接照样认得出")
    func timedOutKeepsLinkNote() async throws {
        let box = try AttachmentSandbox(name: "int-\(UUID().uuidString.prefix(8))")
        defer { box.clear() }
        let original = try box.file("a.png")
        let link = try box.store.makeDirectory().appendingPathComponent("原件链接.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
        let gate = Gate()
        defer { gate.open(); gate.open() }
        let attachment = InputAttachment(path: link.path, name: "a.png", kind: .image)
        let ready = await MainAgentPort.prepared([attachment, attachment], converting: true, deadline: .milliseconds(100),
                                                 linkRoot: box.store.root) { gate.load($0) }
        #expect(ready.map(\.problem) == ["画面没带上:读得太久", "画面没带上:读得太久"])
        #expect(ready.map(\.isLink) == [true, true])
    }

    @Test("系统共用的后台线程池被占满时读图照常:转码不排那张池子")
    func imageLoadSurvivesExhaustedGlobalPool() async throws {
        let box = try AttachmentSandbox(name: "pool-\(UUID().uuidString.prefix(8))")
        defer { box.clear() }
        let picture = try box.file("a.png", AttachmentSandbox.image())
        // 在全局队列上用信号量占住 64 个线程(本机实测池子上限;上限更高的机器上这条照样过,只是不再卡这条路)。
        // 2026-12-29 全量门禁就是这样红的:几十个子进程同时被等退出把池子占满,读图排不上,落成「读得太久」
        let gate = DispatchSemaphore(value: 0)
        for _ in 0..<64 { DispatchQueue.global(qos: .utility).async { gate.wait() } }
        defer { for _ in 0..<64 { gate.signal() } }
        try await Task.sleep(for: .seconds(1)) // 等它们各自进入等待(全量并行、机器吃紧时线程起得慢)
        let attachment = InputAttachment(path: picture.path, name: "a.png", kind: .image)
        let ready = await MainAgentPort.prepared([attachment], converting: true, deadline: .seconds(3), linkRoot: box.store.root)
        #expect(ready.first?.jpeg != nil, "池子被占满时读图还是超时:\(ready.first?.problem ?? "没有结果")")
    }

    @Test("应用包与指向文件夹的链接添加时记成文件夹(发送前不再查盘,靠这个种类不建链接)")
    func packagesAreFolders() async throws {
        let box = try AttachmentSandbox(name: "int-\(UUID().uuidString.prefix(8))")
        defer { box.clear() }
        let package = box.files.appendingPathComponent("工具.app", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        let pointer = box.files.appendingPathComponent("指过去")
        try FileManager.default.createSymbolicLink(at: pointer, withDestinationURL: box.files)
        let input = ChatInputModel(store: box.store)
        await TestWaits.value(input.add([.file(package), .file(pointer)]), within: .seconds(20))
        #expect(input.attachments.map(\.attachment.kind) == [.folder, .folder])
    }
}
