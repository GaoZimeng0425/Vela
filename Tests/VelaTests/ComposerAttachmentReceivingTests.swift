import AppKit
import Session
import SwiftUI
import Testing
import TestTempRoot
import TestWaits
import UniformTypeIdentifiers
@testable import StatusSurface
@testable import Vela

/// 对方现写的文件:假的承诺,什么时候交由测试说了算
private final class FakePromise: PromisedFiles {
    var announcedCount = 1
    var namedCount = 1
    var contentTypes = ["public.png"]
    private(set) var directory: URL?
    private var send: (@Sendable (URL, String?) -> Void)?

    init(announced: Int = 1, named: Int = 1) {
        announcedCount = announced
        namedCount = named
    }

    func write(into directory: URL, deliver: @escaping @Sendable (URL, String?) -> Void) {
        self.directory = directory
        send = deliver
    }

    /// 像对方那样:先写进给的目录,再回话
    func deliver(_ name: String) throws -> URL {
        let url = try #require(directory).appendingPathComponent(name)
        try Data(name.utf8).write(to: url)
        send?(url, nil)
        return url
    }

    /// 回话时报一个别处的文件
    func report(_ url: URL) { send?(url, nil) }
}

@MainActor
@Suite("等着交过来的附件", .timeLimit(.minutes(2)))
struct ComposerAttachmentReceivingTests {
    private final class Heard { var notices: [String] = []; var spoken: [String] = [] }

    private func withInput(_ body: @MainActor (ChatInputModel, AttachmentSandbox, Heard) async throws -> Void) async throws {
        let sandbox = try AttachmentSandbox()
        defer { sandbox.clear() }
        let input = ChatInputModel(store: sandbox.store)
        let heard = Heard()
        input.notice = { heard.notices.append($0) }
        try await ScreenReader.$post.withValue({ text, _ in heard.spoken.append(text) }) {
            try await body(input, sandbox, heard)
        }
    }

    private func settled(_ input: ChatInputModel) async -> Bool {
        await TestWaits.untilOnMain(within: .seconds(20)) { input.pendingIntakes == 0 }
    }

    private func names(_ input: ChatInputModel) -> [String] { input.attachments.map(\.attachment.name) }

    @Test("一次拖的几个到齐了才一起加,按拖的次序;一个接收者交好几个、比报的多的都收")
    func order() async throws {
        try await withInput { input, _, heard in
            let first = FakePromise(), second = FakePromise(announced: 1, named: 2)
            input.receive([first, second])
            _ = try second.deliver("乙.txt")
            _ = try second.deliver("丙.txt")
            #expect(input.attachments.isEmpty && input.pendingIntakes == 1)
            _ = try first.deliver("甲.txt")
            #expect(await settled(input))
            #expect(names(input) == ["甲.txt", "乙.txt", "丙.txt"])
            #expect(heard.spoken == ["已添加3 个附件"])
            _ = try second.deliver("丁.txt") // 比两处报的都多
            #expect(await TestWaits.untilOnMain(within: .seconds(20)) { input.attachments.count == 4 })
            #expect(heard.notices.isEmpty)
        }
    }

    @Test("超过上限的不叫对方写;写了多出来的删掉;只说一句")
    func overLimit() async throws {
        try await withInput { input, sandbox, heard in
            await TestWaits.value(input.add(try (0..<9).map { try .file(sandbox.file("\($0).txt")) }), within: .seconds(20))
            let many = FakePromise(announced: 1, named: 2), never = FakePromise()
            input.receive([many, never])
            #expect(never.directory == nil)
            _ = try many.deliver("收下.txt")
            let extra = try many.deliver("装不下.txt")
            #expect(await settled(input))
            #expect(names(input).last == "收下.txt" && input.attachments.count == 10)
            #expect(!FileManager.default.fileExists(atPath: extra.path))
            #expect(heard.notices == [AttachmentIntake.overLimit(2)])
        }
    }

    @Test("超时:到了的照加,没到的说一句,之后到的不收、删掉")
    func timeout() async throws {
        try await withInput { input, _, heard in
            let first = FakePromise(), second = FakePromise()
            input.receive([first, second], timeout: .milliseconds(200))
            _ = try first.deliver("到了.txt")
            #expect(await settled(input))
            #expect(await TestWaits.untilOnMain(within: .seconds(20)) { names(input) == ["到了.txt"] })
            #expect(heard.notices.count == 1)
            let late = try second.deliver("迟到.txt")
            #expect(await TestWaits.untilOnMain(within: .seconds(20)) { !FileManager.default.fileExists(atPath: late.path) })
            #expect(input.attachments.count == 1)
        }
    }

    @Test("对方报来的文件不在给它的目录里:不收、不改它的权限、不删")
    func elsewhere() async throws {
        try await withInput { input, sandbox, heard in
            let old = try sandbox.store.save(Data("旧".utf8), name: "旧.txt")
            let outside = try sandbox.file("别处.txt")
            for url in [old, outside] {
                try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
                let promise = FakePromise()
                input.receive([promise])
                promise.report(url)
                #expect(await settled(input))
                #expect(try AttachmentSandbox.permissions(url) == 0o644)
            }
            #expect(input.attachments.isEmpty && heard.notices.count == 2)
        }
    }

    @Test("对方现写的文件:从草稿移除时删掉")
    func removePromised() async throws {
        try await withInput { input, _, _ in
            let promise = FakePromise()
            input.receive([promise])
            let url = try promise.deliver("照片.txt")
            #expect(await settled(input))
            #expect(await TestWaits.untilOnMain(within: .seconds(20)) { input.attachments.count == 1 })
            input.removeAttachment(try #require(input.attachments.first).id)
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
    }

    @Test("点掉「正在接收」:发送立即恢复,后到的不收;之后再加照常")
    func abandon() async throws {
        try await withInput { input, sandbox, _ in
            let promise = FakePromise()
            input.receivingDelay = .milliseconds(10)
            input.receive([promise])
            #expect(await TestWaits.untilOnMain(within: .seconds(20)) { input.showsReceiving })
            input.abandonIntakes()
            #expect(input.pendingIntakes == 0 && !input.showsReceiving)
            let late = try promise.deliver("迟到.txt")
            #expect(await TestWaits.untilOnMain(within: .seconds(20)) { !FileManager.default.fileExists(atPath: late.path) })
            #expect(input.attachments.isEmpty)
            await TestWaits.value(input.add([.file(try sandbox.file("后来的.txt"))]), within: .seconds(20))
            #expect(names(input) == ["后来的.txt"] && input.pendingIntakes == 0)
        }
    }

    @Test("点掉「正在接收」只管没到的:之前收下的(还在草稿里的、已经发出去的)文件都还在")
    func abandonKeepsEarlier() async throws {
        try await withInput { input, _, _ in
            var kept: [URL] = []
            for name in ["发出去的.txt", "草稿里的.txt"] {
                input.attachments = [] // 发送就是把草稿清空,文件留给收下的一方
                let promise = FakePromise()
                input.receive([promise])
                kept.append(try promise.deliver(name))
                #expect(await settled(input))
                #expect(await TestWaits.untilOnMain(within: .seconds(20)) { names(input) == [name] })
            }
            input.receive([FakePromise()])
            input.abandonIntakes()
            for url in kept { #expect(FileManager.default.fileExists(atPath: url.path), "\(url.lastPathComponent) 被删了") }
            #expect(names(input) == ["草稿里的.txt"])
        }
    }

    @Test("放弃时正在存盘的那一批:不进草稿,存下的删掉,原文件不动")
    func abandonLocal() async throws {
        try await withInput { input, sandbox, _ in
            let shot = try sandbox.file("截屏.png", AttachmentSandbox.image(), in: sandbox.shots)
            let task = input.add([.file(shot)])
            input.abandonIntakes()
            await TestWaits.value(task, within: .seconds(20))
            #expect(input.attachments.isEmpty && input.pendingIntakes == 0)
            #expect(FileManager.default.fileExists(atPath: shot.path))
            #expect((try? FileManager.default.contentsOfDirectory(atPath: sandbox.root.path))?.isEmpty != false)
        }
    }

    @Test("转眼就好的不出占位块")
    func noFlash() async throws {
        try await withInput { input, sandbox, _ in
            var shown: [Bool] = []
            let watching = input.$showsReceiving.sink { shown.append($0) }
            defer { watching.cancel() }
            input.receivingDelay = .seconds(30)
            await TestWaits.value(input.add([.file(try sandbox.file("快.txt"))]), within: .seconds(20))
            #expect(!shown.contains(true))
        }
    }

    @Test("图片数据按序号起名;加上、移除各念一句;图标添加时就取好")
    func naming() async throws {
        try await withInput { input, _, heard in
            let image = try AttachmentSandbox.image()
            let paste = AttachmentSource.imageData(image, type: .png, name: "粘贴的图片")
            await TestWaits.value(input.add([paste, paste]), within: .seconds(20))
            await TestWaits.value(input.add([paste]), within: .seconds(20))
            #expect(names(input) == ["粘贴的图片.png", "粘贴的图片 2.png", "粘贴的图片 3.png"])
            #expect(input.attachments.allSatisfy { $0.icon != nil })
            input.removeAttachment(input.attachments[1].id)
            #expect(heard.spoken.last == "已移除附件 粘贴的图片 2.png")
            #expect(heard.spoken.first == "已添加2 个附件")
        }
    }

    @Test("文件不在的附件不能点开")
    func revealable() throws {
        let sandbox = try AttachmentSandbox()
        defer { sandbox.clear() }
        let here = try sandbox.file("在.txt")
        func shown(_ path: String?) -> MessageAttachmentDisplay { .init(name: "x", isImage: false, thumbnail: nil, originalPath: path) }
        #expect(shown(here.path).revealable != nil)
        #expect(shown(nil).revealable == nil && shown(here.path + ".没有").revealable == nil)
    }
}
