import AppKit
import Foundation
import Session
import Testing
@testable import Vela

/// 组装根的接线(`ComposerCommandActions.wired(to:)`):AppEnvironment 在单测里建不起来(只有全量装配的 shared),
/// 这里用一个假的接线对象走同一个工厂,确认 /compact、/reload 接上后出现在列表里,且各落到对的地方
@MainActor
@Suite("输入框命令弹窗·组装接线", .timeLimit(.minutes(1)))
struct ComposerCommandWiringTests {
    private final class FakeTarget: ComposerCommandTarget {
        var calls: [String] = []
        var taskPanelOpen = false
        var notices: [String] = []
        var onNotice: ((String) -> Void)?
        var onCompact: (() -> Void)?
        var resumables: [ResumableConversation] = []
        var onResume: (() -> Void)?

        func startOverAgent() { calls.append("new") }
        func interruptAll() { calls.append("stop") }
        func toggleTaskPanel() { calls.append("tasks") }
        func compactConversation() async {
            calls.append("compact")
            onCompact?()
        }
        func reloadConfiguration() async -> String { "已重新加载" }
        func addChatNotice(_ text: String) {
            notices.append(text)
            onNotice?(text)
        }
        func openSettings(at page: SettingsPage?) { calls.append("settings:\(page?.rawValue ?? "-")") }
        /// 为真时读旧对话停在半路,等测试放行(`releaseList`)
        var holdList = false
        var onListHeld: (() -> Void)?
        private var listGate: CheckedContinuation<Void, Never>?

        func resumableConversations() async -> [ResumableConversation] {
            let list = resumables
            if holdList {
                await withCheckedContinuation { continuation in
                    listGate = continuation
                    onListHeld?()
                }
            }
            return list
        }

        func releaseList() {
            listGate?.resume()
            listGate = nil
        }
        func resumeConversation(_ id: String) async {
            calls.append("resume:\(id)")
            onResume?()
        }
    }

    private func type(_ text: String, into textView: NSTextView, model: ComposerMenuModel) {
        textView.string = text
        textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        model.textChanged(in: textView)
    }

    private func model(for target: FakeTarget) -> ComposerMenuModel {
        let name = "ComposerCommandWiringTests.\(UUID().uuidString)"
        return ComposerMenuModel(actions: .wired(to: target), defaults: UserDefaults(suiteName: name)!,
                                 loadSkills: { SkillLibrary.Loaded() }, yieldEscape: { _ in }, nextTick: { _ in },
                                 announce: { _ in })
    }

    @Test("组装后 /compact 与 /reload 都在列表里")
    func compactAndReloadListed() {
        let model = model(for: FakeTarget())
        let textView = NSTextView()
        type("/", into: textView, model: model)
        let titles = model.state.candidates.map(\.title)
        #expect(titles.contains("/compact"))
        #expect(titles.contains("/reload"))
    }

    @Test("/compact 落到压缩;/reload 的摘要进对话列表的提示行")
    func compactAndReloadRoute() async {
        let target = FakeTarget()
        let model = model(for: target)
        let textView = NSTextView()
        await withCheckedContinuation { continuation in
            target.onCompact = { continuation.resume() }
            type("/compact", into: textView, model: model)
            model.pick(model.state.candidates.first { $0.title == "/compact" }!)
        }
        #expect(target.calls == ["compact"])
        let notice: String = await withCheckedContinuation { continuation in
            target.onNotice = { continuation.resume(returning: $0) }
            type("/reload", into: textView, model: model)
            model.pick(model.state.candidates.first { $0.title == "/reload" }!)
        }
        #expect(notice == "已重新加载")
    }

    @Test("/resume:后台读完列出旧对话(最近的在前、紧跟 /new),选中一条切回;没有旧对话时只有一行说明,选中什么也不做")
    func resumeListedAndRoutes() async throws {
        let target = FakeTarget()
        let late = Date(timeIntervalSince1970: 1_800_000_000)
        target.resumables = [
            ResumableConversation(id: "20270115-060000-bbbbbb", lastAt: late, firstSaid: "新一点的", messageCount: 4),
            ResumableConversation(id: "20270101-060000-aaaaaa", lastAt: late.addingTimeInterval(-86_400),
                                  firstSaid: "旧的事", messageCount: 2),
        ]
        let model = model(for: target)
        let textView = NSTextView()
        type("/resume", into: textView, model: model)
        #expect(model.state.candidates.map(\.detail) == [ComposerCommands.loadingResumesHint])  // 头一次:还在读
        await model.resumeLoad?.value
        let rows = model.state.candidates
        #expect(rows.map(\.detail) == ["新一点的 · 4 条", "旧的事 · 2 条"])
        #expect(rows.first?.title == "/resume " + MainAgentRunner.resumeTime(late))
        type("/", into: textView, model: model)
        await model.resumeLoad?.value
        let titles = model.state.candidates.map(\.title)
        #expect(titles.firstIndex(of: "/new").map { titles[$0 + 1] } == rows.first?.title)

        await withCheckedContinuation { continuation in
            target.onResume = { continuation.resume() }
            type("/resume", into: textView, model: model)
            model.pick(rows[1])
        }
        #expect(target.calls == ["resume:20270101-060000-aaaaaa"])
        // 行的身份按会话号(同一分钟的两本标题会一样)
        #expect(rows.map(\.id) == ["resume:20270115-060000-bbbbbb", "resume:20270101-060000-aaaaaa"])

        // 切回之后旧表作废:再弹出先显示「正在读取」,不拿切回前的表
        target.resumables = []
        type("/resume", into: textView, model: model)
        #expect(model.state.candidates.map(\.detail) == [ComposerCommands.loadingResumesHint])
        await model.resumeLoad?.value
        let hint = try #require(model.state.candidates.first)
        #expect(model.state.candidates.count == 1 && hint.detail == ComposerCommands.noResumesHint)
        model.pick(hint)
        #expect(target.calls == ["resume:20270101-060000-aaaaaa"])
    }

    @Test("/resume:切回时还在读的那趟作废,切回前读出的表不写回;收起弹窗也作废正在读的")
    func resumeCancelsPendingLoad() async throws {
        let target = FakeTarget()
        let late = Date(timeIntervalSince1970: 1_800_000_000)
        target.resumables = [ResumableConversation(id: "20270101-060000-aaaaaa", lastAt: late, firstSaid: "旧的事", messageCount: 2)]
        let model = model(for: target)
        let textView = NSTextView()
        type("/resume", into: textView, model: model)
        await model.resumeLoad?.value
        let row = try #require(model.state.candidates.first)

        // 再弹出:后台那趟停在半路,这时选中切回
        target.holdList = true
        await withCheckedContinuation { continuation in
            target.onListHeld = { continuation.resume() }
            model.close()  // 收起再弹出才重读
            type("/resume", into: textView, model: model)
        }
        let stale = try #require(model.resumeLoad)
        await withCheckedContinuation { continuation in
            target.onResume = { continuation.resume() }
            model.pick(row)
        }
        #expect(stale.isCancelled)
        target.holdList = false
        target.releaseList()
        await stale.value
        type("/resume", into: textView, model: model)
        #expect(model.state.candidates.map(\.detail) == [ComposerCommands.loadingResumesHint])  // 旧表没写回
        await model.resumeLoad?.value

        // 收起弹窗:正在读的那趟作废
        target.holdList = true
        await withCheckedContinuation { continuation in
            target.onListHeld = { continuation.resume() }
            model.close()
            type("/resume", into: textView, model: model)
        }
        let pending = try #require(model.resumeLoad)
        model.close()
        #expect(pending.isCancelled)
        target.releaseList()
        await pending.value
    }

    @Test("其余接线:重新开始、停止、任务面板、设置")
    func otherRoutes() {
        let target = FakeTarget()
        let model = model(for: target)
        let textView = NSTextView()
        for name in ["new", "stop", "tasks", "settings", "model"] {
            type("/" + name, into: textView, model: model)
            model.pick(model.state.candidates.first { $0.title == "/" + name }!)
        }
        #expect(target.calls == ["new", "stop", "tasks", "settings:-", "settings:models"])
    }
}
