import AppKit
import Foundation
import Session
import Testing
import TestTempRoot
import TestWaits
@testable import Vela

/// 组装根的接线(`ComposerCommandActions.wired(to:)`):AppEnvironment 在单测里建不起来(只有全量装配的 shared),
/// 这里用一个假的接线对象走同一个工厂,确认 /compact、/reload 接上后出现在列表里,且各落到对的地方
@MainActor
@Suite("输入框命令弹窗·组装接线", .windowTurn, .timeLimit(.minutes(5)))
struct ComposerCommandWiringTests {
    /// 等一个结果最多多久。窗口布局的测试同时在跑、机器又忙时,主线程要排十来秒的队,默认的 5 秒会误红;条件一满足就往下走
    private let patience = ChatWindowApprovalProbe.patience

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
        func showMemory() { calls.append("memory") }
        func compactConversation() async {
            calls.append("compact")
            onCompact?()
        }

        func dreamNow() { calls.append("dream") }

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
        let name = TestTempRoot.suiteName("ComposerCommandWiringTests")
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
        // 实现退化、回调不来时,到上限报红、不再挂住
        _ = await TestWaits.boundedOnMain(within: patience) {
            await withCheckedContinuation { continuation in
                target.onCompact = { continuation.resume() }
                type("/compact", into: textView, model: model)
                model.pick(model.state.candidates.first { $0.title == "/compact" }!)
            }
        }
        #expect(target.calls == ["compact"])
        let notice: String? = await TestWaits.boundedOnMain(within: patience) {
            await withCheckedContinuation { continuation in
                target.onNotice = { continuation.resume(returning: $0) }
                type("/reload", into: textView, model: model)
                model.pick(model.state.candidates.first { $0.title == "/reload" }!)
            }
        }
        #expect(notice == "已重新加载")
    }

    /// 等一个信号(`arm` 拿到「到了」的回调),最多等 `patience`:到了交回 true,超时交回 false——测试不会挂住
    private func signal(_ arm: (@escaping @MainActor () -> Void) -> Void) async -> Bool {
        final class Once { var done = false }
        let once = Once()
        return await withCheckedContinuation { continuation in
            let finish: @MainActor (Bool) -> Void = { ok in
                guard !once.done else { return }
                once.done = true
                continuation.resume(returning: ok)
            }
            arm { finish(true) }
            Task { @MainActor in
                try? await Task.sleep(for: patience)
                finish(false)
            }
        }
    }

    private func pickResume(_ textView: NSTextView, _ model: ComposerMenuModel) throws {
        type("/resume", into: textView, model: model)
        model.pick(try #require(model.state.candidates.first { $0.title == "/resume" }))
    }

    @Test("/resume 两步:命令列表里一条(紧跟 /new),选中后列出旧对话(最近的在前),再选一段切回;切回后旧表作废")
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
        type("/", into: textView, model: model)
        let titles = model.state.candidates.map(\.title)
        #expect(titles.firstIndex(of: "/new").map { titles[$0 + 1] } == "/resume")
        #expect(titles.filter { $0.hasPrefix("/resume") } == ["/resume"])
        if let load = model.resumeLoad { _ = await TestWaits.finished(load, within: patience) }
        model.close()

        try pickResume(textView, model)
        if let load = model.resumeLoad { _ = await TestWaits.finished(load, within: patience) }
        let rows = model.state.candidates
        #expect(rows.map(\.title) == ["新一点的", "旧的事"])
        #expect(rows.map(\.detail) == ["\(MainAgentRunner.resumeTime(late)) · 4 条",
                                       "\(MainAgentRunner.resumeTime(late.addingTimeInterval(-86_400))) · 2 条"])
        // 行的身份按会话号(两段的第一句可能相同)
        #expect(rows.map(\.id) == ["resume:20270115-060000-bbbbbb", "resume:20270101-060000-aaaaaa"])
        #expect(await signal { done in
            target.onResume = done
            model.pick(rows[1])
        })
        #expect(target.calls == ["resume:20270101-060000-aaaaaa"])
        #expect(textView.string.isEmpty)

        // 切回之后旧表作废:再进列表先显示「正在读取」,不拿切回前的表
        target.resumables = []
        try pickResume(textView, model)
        #expect(model.state.sections.first?.hint == ComposerCommands.loadingResumesHint)
        if let load = model.resumeLoad { _ = await TestWaits.finished(load, within: patience) }
        #expect(model.state.candidates.isEmpty && model.state.sections.first?.hint == ComposerCommands.noResumesHint)
        #expect(target.calls == ["resume:20270101-060000-aaaaaa"])
    }

    @Test("/resume:切回时还在读的那趟作废,切回前读出的表不写回;收起弹窗也作废正在读的")
    func resumeCancelsPendingLoad() async throws {
        let target = FakeTarget()
        let late = Date(timeIntervalSince1970: 1_800_000_000)
        target.resumables = [ResumableConversation(id: "20270101-060000-aaaaaa", lastAt: late, firstSaid: "旧的事", messageCount: 2)]
        let model = model(for: target)
        let textView = NSTextView()
        try pickResume(textView, model)
        if let load = model.resumeLoad { _ = await TestWaits.finished(load, within: patience) }
        let row = try #require(model.state.candidates.first)

        // 再弹出:后台那趟停在半路,这时用记下的表选中切回
        target.holdList = true
        #expect(await signal { done in
            target.onListHeld = done
            model.close() // 收起再弹出才重读
            type("/resume", into: textView, model: model)
        })
        let stale = try #require(model.resumeLoad)
        model.pick(try #require(model.state.candidates.first { $0.title == "/resume" }))
        #expect(model.state.candidates.map(\.id) == [row.id])
        #expect(await signal { done in
            target.onResume = done
            model.pick(row)
        })
        #expect(stale.isCancelled)
        target.holdList = false
        target.releaseList()
        _ = await TestWaits.finished(stale, within: patience)
        try pickResume(textView, model)
        #expect(model.state.sections.first?.hint == ComposerCommands.loadingResumesHint) // 旧表没写回
        if let load = model.resumeLoad { _ = await TestWaits.finished(load, within: patience) }

        // 收起弹窗:正在读的那趟作废
        target.holdList = true
        #expect(await signal { done in
            target.onListHeld = done
            model.close()
            type("/resume", into: textView, model: model)
        })
        let pending = try #require(model.resumeLoad)
        model.close()
        #expect(pending.isCancelled)
        target.releaseList()
        _ = await TestWaits.finished(pending, within: patience)
    }

    @Test("其余接线:重新开始、停止、任务面板、设置")
    func otherRoutes() {
        let target = FakeTarget()
        let model = model(for: target)
        let textView = NSTextView()
        for name in ["new", "stop", "tasks", "memory", "settings", "model"] {
            type("/" + name, into: textView, model: model)
            model.pick(model.state.candidates.first { $0.title == "/" + name }!)
        }
        #expect(target.calls == ["new", "stop", "tasks", "memory", "settings:-", "settings:models"])
    }
}
