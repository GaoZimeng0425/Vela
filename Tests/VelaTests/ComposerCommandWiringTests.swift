import AppKit
import Foundation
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
