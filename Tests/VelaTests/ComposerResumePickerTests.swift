import AppKit
import Foundation
import Session
import SwiftUI
import Testing
import TestTempRoot
import TestWaits
@testable import Vela

/// /resume 两步选择(ADR-0032 修订):命令列表里只一条 /resume,选中后弹窗原地换成旧对话列表;
/// Esc 从列表退回命令列表,再按才收起;选中一段收起、清掉输入框里的 /resume、切回;列表里接着打字按第一句过滤
@MainActor
@Suite("输入框命令弹窗·切回旧对话两步选", .windowTurn, .timeLimit(.minutes(5)))
struct ComposerResumePickerTests {
    private final class Log {
        var resumed: [String] = []
        var sent = false
        var list: [ResumableConversation]? = []
        var shift = false
    }

    private static let late = Date(timeIntervalSince1970: 1_800_000_000)
    private static let two = [
        ResumableConversation(id: "20270115-060000-bbbbbb", lastAt: late, firstSaid: "新一点的事\n第二行", messageCount: 4),
        ResumableConversation(id: "20270101-060000-aaaaaa", lastAt: late.addingTimeInterval(-86_400), firstSaid: "旧的事", messageCount: 2),
    ]

    private func makeModel(_ log: Log) -> ComposerMenuModel {
        var actions = ComposerCommandActions()
        actions.listResumable = { log.list ?? [] }
        actions.resume = { log.resumed.append($0) }
        let name = TestTempRoot.suiteName("ComposerResumePickerTests")
        return ComposerMenuModel(actions: actions, defaults: UserDefaults(suiteName: name)!,
                                 loadSkills: { SkillLibrary.Loaded() }, yieldEscape: { _ in }, nextTick: { _ in },
                                 isShiftDown: { log.shift }, announce: { _ in })
    }

    private func type(_ text: String, into textView: NSTextView, model: ComposerMenuModel) {
        textView.string = text
        textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        model.textChanged(in: textView)
    }

    /// 打 /res 并等旧对话在后台读完,回车选中 /resume
    private func openPicker(_ log: Log, text: String = "/res") async -> (ComposerMenuModel, NSTextView) {
        let model = makeModel(log)
        let textView = NSTextView()
        type(text, into: textView, model: model)
        if let load = model.resumeLoad { _ = await TestWaits.finished(load) }
        #expect(model.state.selected?.title == "/resume")
        #expect(model.handle(#selector(NSResponder.insertNewline(_:))))
        return (model, textView)
    }

    @Test("命令列表里 /resume 只一条,说明「切回一段旧对话」;/res 过滤得到它")
    func singleCommandRow() async {
        let log = Log()
        log.list = Self.two
        let model = makeModel(log)
        let textView = NSTextView()
        type("/", into: textView, model: model)
        if let load = model.resumeLoad { _ = await TestWaits.finished(load) }
        let rows = model.state.candidates.filter { $0.matchName.hasPrefix("resume") }
        #expect(rows.map(\.title) == ["/resume"])
        #expect(rows.first?.detail == "切回一段旧对话")
        type("/res", into: textView, model: model)
        #expect(model.state.selected?.title == "/resume")
        #expect(model.state.candidates.filter { $0.title.hasPrefix("/resume") }.count == 1)
    }

    @Test("选中 /resume:不提交、不切回,输入框补成 /resume,弹窗原地换成「旧对话」列表(第一句作名称,时刻与条数作说明,最近的在前)")
    func pickOpensConversationList() async {
        let log = Log()
        log.list = Self.two
        let (model, textView) = await openPicker(log)
        #expect(textView.string == "/resume")
        #expect(log.resumed.isEmpty)
        #expect(model.state.isOpen)
        #expect(model.state.sections.map(\.title) == ["旧对话"])
        #expect(model.state.candidates.map(\.title) == ["新一点的事", "旧的事"])
        #expect(model.state.candidates.map(\.detail) == [
            "\(MainAgentRunner.resumeTime(Self.late)) · 4 条",
            "\(MainAgentRunner.resumeTime(Self.late.addingTimeInterval(-86_400))) · 2 条",
        ])
        #expect(model.state.selected?.title == "新一点的事")
    }

    @Test("键盘下移、回车选中一段:收起弹窗,清掉输入框里的 /resume(前面的字留着),切回那段")
    func pickConversationResumes() async {
        let log = Log()
        log.list = Self.two
        let (model, textView) = await openPicker(log, text: "先说 /res")
        #expect(model.handle(#selector(NSResponder.moveDown(_:))))
        #expect(model.handle(#selector(NSResponder.insertNewline(_:))))
        #expect(log.resumed == ["20270101-060000-aaaaaa"])
        #expect(textView.string == "先说 ")
        #expect(!model.state.isOpen)
    }

    @Test("鼠标点一段:同回车")
    func clickConversationResumes() async throws {
        let log = Log()
        log.list = Self.two
        let (model, textView) = await openPicker(log)
        let row = try #require(model.state.candidates.last)
        model.hover(row)
        model.pick(row)
        #expect(log.resumed == ["20270101-060000-aaaaaa"])
        #expect(textView.string.isEmpty)
        #expect(!model.state.isOpen)
    }

    @Test("Esc:先从旧对话列表退回命令列表(高亮在 /resume),再按才收起")
    func escapeStepsBack() async {
        let log = Log()
        log.list = Self.two
        let (model, _) = await openPicker(log)
        #expect(model.handle(#selector(NSResponder.cancelOperation(_:))))
        #expect(model.state.isOpen)
        #expect(model.state.sections.first?.title == "命令")
        #expect(model.state.selected?.title == "/resume")
        #expect(model.handle(#selector(NSResponder.cancelOperation(_:))))
        #expect(!model.state.isOpen)
        #expect(log.resumed.isEmpty)
    }

    @Test("列表里接着打字:按第一句原话过滤;删回 /resume 之前就退出列表")
    func typingFilters() async {
        let log = Log()
        log.list = Self.two
        let (model, textView) = await openPicker(log)
        type("/resume 旧", into: textView, model: model)
        #expect(model.state.sections.map(\.title) == ["旧对话"])
        #expect(model.state.candidates.map(\.title) == ["旧的事"])
        type("/resume 没有这句", into: textView, model: model)
        #expect(model.state.candidates.isEmpty)
        #expect(model.state.sections.first?.hint == ComposerCommands.noMatchingResumesHint)
        #expect(model.handle(#selector(NSResponder.insertNewline(_:)))) // 没有可选的:回车也不发出去
        type("/resume", into: textView, model: model)
        #expect(model.state.candidates.count == 2)
        type("/resum", into: textView, model: model)
        #expect(model.state.sections.first?.title == "命令")
    }

    @Test("还在读时显示「正在读取旧对话…」,读完换上;没有旧对话时一行说明;回车不发出去")
    func loadingAndEmpty() async throws {
        let log = Log()
        log.list = []
        let (model, _) = await openPicker(log)
        #expect(model.state.candidates.isEmpty)
        #expect(model.state.sections.first?.hint == ComposerCommands.noResumesHint)
        #expect(model.handle(#selector(NSResponder.insertNewline(_:))))
        #expect(log.resumed.isEmpty)

        // 头一次读还没完就进了列表:先显示「正在读取」,读完换上
        let slow = Log()
        slow.list = Self.two
        let model2 = makeModel(slow)
        let textView = NSTextView()
        type("/res", into: textView, model: model2)
        let load = try #require(model2.resumeLoad)
        #expect(model2.handle(#selector(NSResponder.insertNewline(_:))))
        #expect(model2.state.sections.first?.hint == ComposerCommands.loadingResumesHint)
        _ = await TestWaits.finished(load)
        #expect(model2.state.candidates.map(\.title) == ["新一点的事", "旧的事"])
    }

    @Test("列表里打了过滤串再 Esc:过滤串删掉、文字回到「…/resume」,退回命令列表;回车再进列表、回车选一段,文字只剩前面的")
    func escapeDropsFilterText() async {
        for prefix in ["", "先说 "] {
            let log = Log()
            log.list = Self.two
            let (model, textView) = await openPicker(log, text: prefix + "/res")
            type(prefix + "/resume 旧", into: textView, model: model)
            #expect(model.state.candidates.map(\.title) == ["旧的事"])
            #expect(model.handle(#selector(NSResponder.cancelOperation(_:))))
            #expect(textView.string == prefix + "/resume")
            #expect(model.state.selected?.title == "/resume")
            #expect(model.handle(#selector(NSResponder.insertNewline(_:))))
            #expect(textView.string == prefix + "/resume")
            #expect(model.state.candidates.map(\.title) == ["新一点的事", "旧的事"])
            #expect(model.handle(#selector(NSResponder.insertNewline(_:))))
            #expect(log.resumed == ["20270115-060000-bbbbbb"])
            #expect(textView.string == prefix)
        }
    }

    @Test("列表里没有可选的行:回车吞掉不发出去,⇧回车照常交回输入框换行")
    func shiftReturnStillNewline() async {
        let log = Log()
        log.list = []
        let (model, _) = await openPicker(log)
        #expect(model.handle(#selector(NSResponder.insertNewline(_:))))
        log.shift = true
        #expect(!model.handle(#selector(NSResponder.insertNewline(_:))))
        #expect(model.state.isOpen)
    }

    @Test("输入框被程序改了字(发送后清空等):旧对话列表收起")
    func programmaticChangeCloses() async throws {
        final class Draft: ObservableObject { @Published var text = "" }
        struct Host: View {
            @ObservedObject var draft: Draft
            let menu: ComposerMenuModel
            @State private var height: CGFloat = 20
            var body: some View {
                ChatInputField(text: $draft.text, focusToken: 0, onSubmit: {}, height: $height, menu: menu)
            }
        }
        func textView(in view: NSView) -> NSTextView? {
            if let found = view as? NSTextView { return found }
            return view.subviews.lazy.compactMap(textView(in:)).first
        }
        let log = Log()
        log.list = Self.two
        let model = makeModel(log)
        let draft = Draft()
        let hosting = NSHostingView(rootView: Host(draft: draft, menu: model))
        hosting.frame = NSRect(x: 0, y: 0, width: 400, height: 100)
        hosting.layoutSubtreeIfNeeded()
        let field = try #require(textView(in: hosting))
        type("/res", into: field, model: model)
        if let load = model.resumeLoad { _ = await TestWaits.finished(load) }
        #expect(model.handle(#selector(NSResponder.insertNewline(_:))))
        #expect(model.state.picker != nil)
        #expect(draft.text == "/resume")

        draft.text = "别的字"
        hosting.layoutSubtreeIfNeeded()
        #expect(field.string == "别的字")
        // 收起排在下一拍:主队列先进先出,排在它后面的这一拍到了,收起就做完了
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        #expect(!model.state.isOpen)
        #expect(model.state.picker == nil)
    }

    @Test("失焦照旧收起:旧对话列表也收")
    func blurCloses() async {
        let log = Log()
        log.list = Self.two
        let (model, _) = await openPicker(log)
        model.close()
        #expect(!model.state.isOpen)
        #expect(model.state.picker == nil)
    }
}
