import AppKit
import Combine
import Foundation
import Testing
import TestTempRoot
import TestWaits
@testable import Vela

/// 命令弹窗接上真的输入框(NSTextView,不上屏):按键接管、选中后改写文字、命令落到哪里、Esc 让出与收回
@MainActor
@Suite("输入框命令弹窗·接输入框", .windowTurn, .timeLimit(.minutes(3)))
struct ComposerMenuModelTests {
    private final class Log {
        var calls: [String] = []
        var yields: [Bool] = []
        /// 排到「下一拍」的活:测试手动放行
        var ticks: [@MainActor () -> Void] = []
        /// 读屏朗读过的话
        var announced: [String] = []
        var shift = false
    }

    private func skill(_ name: String) -> Skill {
        Skill(name: name, description: "\(name) 的说明", body: "", file: URL(fileURLWithPath: "/tmp/\(name).md"))
    }

    private func makeModel(_ log: Log, defaults: UserDefaults, skills: [String] = ["notes"],
                           compact: Bool = false, permission: Bool = true) -> ComposerMenuModel {
        var actions = ComposerCommandActions(
            startOver: { log.calls.append("new") }, stop: { log.calls.append("stop") },
            toggleTaskPanel: { log.calls.append("tasks") },
            openSettings: { log.calls.append("settings:\($0?.rawValue ?? "-")") })
        if compact { actions.compact = { log.calls.append("compact") } }
        let loaded = SkillLibrary.Loaded(skills: skills.map(skill))
        let model = ComposerMenuModel(actions: actions, defaults: defaults, loadSkills: { loaded },
                                      yieldEscape: { log.yields.append($0) }, nextTick: { log.ticks.append($0) },
                                      isShiftDown: { log.shift }, announce: { log.announced.append($0) })
        model.togglePin = { log.calls.append("pin") }
        if permission { model.openPermissionMenu = { log.calls.append("permission") } }
        model.openMCPConfig = { log.calls.append("mcp") }
        model.openSkillsFolder = { log.calls.append("skills") }
        return model
    }

    private func type(_ text: String, into textView: NSTextView, model: ComposerMenuModel) {
        textView.string = text
        textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
        model.textChanged(in: textView)
    }

    /// 打字并等 skill 库在后台读完(弹出时先显示上次的结果,读完刷新)
    private func typeLoaded(_ text: String, into textView: NSTextView, model: ComposerMenuModel) async throws {
        type(text, into: textView, model: model)
        try await loaded(model)
    }

    /// 等读库的那一趟做完。读盘是假的、不花时间,花时间的是读完要回主线程:一大批窗口测试同时起跑时,
    /// 主线程轮到一次就要排十来秒的队。没等到就停在这里,不往下用没读到的候选
    private func loaded(_ model: ComposerMenuModel, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let load = try #require(model.skillLoad, sourceLocation: sourceLocation)
        try #require(await TestWaits.finished(load, within: ChatWindowApprovalProbe.patience, sourceLocation: sourceLocation), sourceLocation: sourceLocation)
    }

    private func freshDefaults() -> UserDefaults {
        let name = TestTempRoot.suiteName("ComposerMenuModelTests")
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test("回车选中命令:删掉 /token、立刻执行;前面的字留着")
    func enterRunsCommand() {
        let log = Log()
        let model = makeModel(log, defaults: freshDefaults())
        let textView = NSTextView()
        type("先 /new", into: textView, model: model)
        #expect(model.state.isOpen)
        #expect(model.handle(#selector(NSResponder.insertNewline(_:))))
        #expect(textView.string == "先 ")
        #expect(log.calls == ["new"])
        #expect(!model.state.isOpen)
    }

    @Test("Tab 选中 skill:token 换成 $name 加一个空格,不执行任何命令")
    func tabInsertsSkill() async throws {
        let log = Log()
        let model = makeModel(log, defaults: freshDefaults())
        let textView = NSTextView()
        try await typeLoaded("帮我 $no", into: textView, model: model)
        #expect(model.handle(#selector(NSResponder.insertTab(_:))))
        #expect(textView.string == "帮我 $notes ")
        #expect(textView.selectedRange().location == ("帮我 $notes " as NSString).length)
        #expect(log.calls.isEmpty)
    }

    @Test("¥ 触发的也换成 $name")
    func yenBecomesDollar() async throws {
        let model = makeModel(Log(), defaults: freshDefaults())
        let textView = NSTextView()
        try await typeLoaded("¥", into: textView, model: model)
        #expect(model.handle(#selector(NSResponder.insertNewline(_:))))
        #expect(textView.string == "$notes ")
    }

    @Test("没候选时回车不接管(照常发送);上下键也不接管")
    func noCandidatesPassesThrough() async throws {
        let model = makeModel(Log(), defaults: freshDefaults(), skills: [])
        let textView = NSTextView()
        try await typeLoaded("/zzz", into: textView, model: model)
        #expect(!model.handle(#selector(NSResponder.insertNewline(_:))))
        #expect(!model.handle(#selector(NSResponder.moveDown(_:))))
        try await typeLoaded("$", into: textView, model: model) // 没有 skill:只有提示,不是候选
        #expect(model.state.sections.first?.hint == ComposerCommands.noSkillsHint)
        #expect(model.state.isOpen)
        #expect(!model.handle(#selector(NSResponder.insertNewline(_:))))
    }

    @Test("开着时让出 Esc,Esc 收起并收回;同一个查询不再弹")
    func escapeYieldsAndDismisses() {
        let log = Log()
        let model = makeModel(log, defaults: freshDefaults())
        let textView = NSTextView()
        type("/s", into: textView, model: model)
        #expect(log.yields == [true])
        #expect(model.handle(#selector(NSResponder.cancelOperation(_:))))
        #expect(!model.state.isOpen)
        #expect(log.yields == [true, false])
        model.textChanged(in: textView)
        #expect(!model.state.isOpen)
        #expect(!model.handle(#selector(NSResponder.cancelOperation(_:)))) // 关着时 Esc 不接管
    }

    @Test("/effort 几档:当前档标出来,选中写进思考强度")
    func effortWritesPreference() throws {
        let defaults = freshDefaults()
        defaults.set("high", forKey: ModelPreferences.effortKey)
        let model = makeModel(Log(), defaults: defaults)
        let textView = NSTextView()
        type("/effort", into: textView, model: model)
        let efforts = model.state.candidates.filter { $0.title.hasPrefix("/effort") }
        #expect(Set(efforts.map(\.title)) == ["/effort low", "/effort high", "/effort max"]) // 按分数排,短的在前
        #expect(efforts.filter(\.isCurrent).map(\.title) == ["/effort high"])
        model.pick(try #require(efforts.first { $0.title == "/effort max" }))
        #expect(defaults.string(forKey: ModelPreferences.effortKey) == "max")
        #expect(textView.string.isEmpty)
    }

    @Test("/compact 没接线不列,接上才出")
    func compactOnlyWhenWired() {
        let textView = NSTextView()
        let bare = makeModel(Log(), defaults: freshDefaults())
        type("/compact", into: textView, model: bare)
        #expect(!bare.state.candidates.contains { $0.title == "/compact" })
        let log = Log()
        let wired = makeModel(log, defaults: freshDefaults(), compact: true)
        type("/compact", into: textView, model: wired)
        #expect(wired.state.selected?.title == "/compact")
        #expect(wired.handle(#selector(NSResponder.insertNewline(_:))))
        #expect(log.calls == ["compact"])
    }

    @Test("/reload 没接线不列;接上后执行,返回的摘要交给提示显示")
    func reloadShowsSummary() async {
        let textView = NSTextView()
        let bare = makeModel(Log(), defaults: freshDefaults())
        type("/reload", into: textView, model: bare)
        #expect(!bare.state.candidates.contains { $0.title == "/reload" })

        let wired = makeModel(Log(), defaults: freshDefaults())
        // 等提示显示摘要:实现退化、回调不来时到上限报红、不再挂住
        let shown: String? = await TestWaits.boundedOnMain(within: ChatWindowApprovalProbe.patience) {
            await withCheckedContinuation { continuation in
                wired.actions.reload = { "已重新加载:2 个 skill" }
                wired.actions.showNotice = { continuation.resume(returning: $0) }
                type("/reload", into: textView, model: wired)
                #expect(wired.state.selected?.title == "/reload")
                #expect(wired.handle(#selector(NSResponder.insertNewline(_:))))
                #expect(textView.string.isEmpty)
            }
        }
        #expect(shown == "已重新加载:2 个 skill")
    }

    @Test("其余命令各落到各自的动作")
    func commandsRouteToActions() {
        let log = Log()
        let model = makeModel(log, defaults: freshDefaults())
        let textView = NSTextView()
        for name in ["stop", "settings", "permission", "model", "mcp", "skills", "tasks", "pin"] {
            type("/" + name, into: textView, model: model)
            guard let item = model.state.candidates.first(where: { $0.title == "/" + name }) else {
                Issue.record("没有 /\(name)")
                continue
            }
            model.pick(item)
        }
        #expect(log.calls == ["stop", "settings:-", "permission", "settings:models", "mcp", "skills", "tasks", "pin"])
    }

    @Test("输入框失焦:推迟到下一拍才收起;这一拍里到达的点击照常选中")
    func blurIsDeferredSoClicksLand() async throws {
        let log = Log()
        let model = makeModel(log, defaults: freshDefaults())
        let textView = NSTextView()
        try await typeLoaded("先 $no", into: textView, model: model)
        model.editingEnded()
        #expect(model.state.isOpen) // 还没收:点击在路上
        model.pick(try #require(model.state.selected))
        #expect(textView.string == "先 $notes ")
        log.ticks.forEach { $0() }
        #expect(!model.state.isOpen)
    }

    @Test("输入框失焦而没有点击:下一拍收起")
    func blurClosesOnNextTick() {
        let log = Log()
        let model = makeModel(log, defaults: freshDefaults())
        let textView = NSTextView()
        type("/", into: textView, model: model)
        model.editingEnded()
        #expect(model.state.isOpen)
        #expect(log.ticks.count == 1)
        log.ticks.forEach { $0() }
        #expect(!model.state.isOpen)
        #expect(log.yields == [true, false])
    }

    @Test("指针在弹窗上:失焦到了下一拍也不收(点击还在路上);指针离开时才收")
    func pointerInsideKeepsOpen() {
        let log = Log()
        let model = makeModel(log, defaults: freshDefaults())
        let textView = NSTextView()
        type("/", into: textView, model: model)
        model.setPointerInside(true)
        model.editingEnded()
        log.ticks.forEach { $0() }
        #expect(model.state.isOpen)
        model.setPointerInside(false)
        #expect(!model.state.isOpen)
    }

    @Test("选中后指针记号清掉:选完不再发离开,之后失焦到了下一拍照常收起")
    func pickClearsPointerInside() async throws {
        let log = Log()
        let model = makeModel(log, defaults: freshDefaults())
        let textView = NSTextView()
        try await typeLoaded("$", into: textView, model: model)
        model.setPointerInside(true)
        model.pick(try #require(model.state.selected)) // 弹窗随之消失,不会再有 hover(false)
        type("/", into: textView, model: model)
        model.editingEnded()
        log.ticks.forEach { $0() }
        #expect(!model.state.isOpen)
    }

    @Test("状态没变不写回:同一处光标重复上报不发变更通知")
    func unchangedStateIsNotRepublished() {
        let model = makeModel(Log(), defaults: freshDefaults())
        let textView = NSTextView()
        type("/s", into: textView, model: model)
        var changes = 0
        let token = model.objectWillChange.sink { changes += 1 }
        model.textChanged(in: textView)
        model.close()
        model.close()
        #expect(changes == 1) // 只有第一次收起算变化
        token.cancel()
    }

    @Test("指针进出弹窗但输入框没失焦:不收")
    func pointerLeavingWithoutBlurKeepsOpen() {
        let model = makeModel(Log(), defaults: freshDefaults())
        let textView = NSTextView()
        type("/", into: textView, model: model)
        model.setPointerInside(true)
        model.setPointerInside(false)
        #expect(model.state.isOpen)
    }

    @Test("弹窗开着时 ⇧回车交回输入框换行,不选中;Tab 照常选中")
    func shiftEnterIsNewline() {
        let log = Log()
        let model = makeModel(log, defaults: freshDefaults())
        let textView = NSTextView()
        type("/new", into: textView, model: model)
        log.shift = true
        #expect(!model.handle(#selector(NSResponder.insertNewline(_:))))
        #expect(log.calls.isEmpty)
        #expect(model.handle(#selector(NSResponder.insertTab(_:))))
        #expect(log.calls == ["new"])
    }

    @Test("skill 库在后台读:第一次弹出先给「读取中」,读完刷新;再弹出先用上次的结果")
    func skillsLoadInBackground() async throws {
        let model = makeModel(Log(), defaults: freshDefaults())
        let textView = NSTextView()
        type("$", into: textView, model: model)
        #expect(model.state.sections.first?.hint == ComposerCommands.loadingSkillsHint)
        try await loaded(model)
        #expect(model.state.candidates.map(\.title) == ["$notes"])
        type("", into: textView, model: model)
        type("$", into: textView, model: model)
        #expect(model.state.candidates.map(\.title) == ["$notes"]) // 不等读盘
        try await loaded(model)
    }

    @Test("/permission 没接线(没有权限档菜单)不列")
    func permissionOnlyWhenWired() {
        let model = makeModel(Log(), defaults: freshDefaults(), permission: false)
        let textView = NSTextView()
        type("/permission", into: textView, model: model)
        #expect(!model.state.candidates.contains { $0.title == "/permission" })
    }

    @Test("高亮变了让读屏念出来:弹出时念最佳项,上下键移动念新的那条")
    func announcesHighlight() throws {
        let log = Log()
        let model = makeModel(log, defaults: freshDefaults())
        let textView = NSTextView()
        type("/st", into: textView, model: model)
        #expect(log.announced.last?.hasPrefix("/stop") == true)
        _ = model.handle(#selector(NSResponder.moveDown(_:)))
        #expect(log.announced.count == 2)
        #expect(log.announced.last?.hasPrefix(try #require(model.state.selected).title) == true)
    }

    @Test("失焦收起")
    func closeOnBlur() {
        let log = Log()
        let model = makeModel(log, defaults: freshDefaults())
        let textView = NSTextView()
        type("/", into: textView, model: model)
        model.close()
        #expect(!model.state.isOpen)
        #expect(log.yields == [true, false])
    }
}
