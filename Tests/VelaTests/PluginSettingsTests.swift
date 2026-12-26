import AppKit
import SwiftUI
import Testing
import TestWaits
@testable import Plugins
@testable import Vela

/// 记下页面叫了什么、按测试给的结果回话
private actor FakePlugins: PluginControlling {
    var repositories: [PluginRepositoryInfo]
    var failure: PluginControlError?
    /// 只让开关那一步失败
    var enableFailure: PluginControlError?
    var change = PluginRepositoryChange(id: .github("a/b"), added: ["slack"])
    private(set) var calls: [String] = []
    private(set) var edits: [PluginEdit] = []
    /// 打开那一步进行到一半时插一手
    private var duringSetEnabled: (@Sendable () async -> Void)?
    private nonisolated let feed = AsyncStream<Void>.makeStream()

    init(_ repositories: [PluginRepositoryInfo] = [], failure: String? = nil, enableFailure: String? = nil) {
        self.repositories = repositories
        self.enableFailure = enableFailure.map { PluginControlError(message: $0) }
        self.failure = failure.map { PluginControlError(message: $0) }
    }

    private func answer<Value>(_ call: String, _ value: Value) -> Result<Value, PluginControlError> {
        calls.append(call)
        if let failure { return .failure(failure) }
        return .success(value)
    }

    func overview() -> [PluginRepositoryInfo] { repositories }
    nonisolated func changes() -> AsyncStream<Void> { feed.stream }
    func publish(_ repositories: [PluginRepositoryInfo]) {
        self.repositories = repositories
        feed.continuation.yield()
    }

    func onSetEnabled(_ work: @escaping @Sendable () async -> Void) { duringSetEnabled = work }
    func add(_ address: String) -> Result<PluginRepositoryChange, PluginControlError> { answer("add \(address)", change) }
    func update(_: PluginRepositoryID) -> Result<PluginRepositoryChange, PluginControlError> { answer("update", change) }
    func remove(_: PluginRepositoryID) -> Result<Void, PluginControlError> { answer("remove", ()) }
    func setEnabled(_ enabled: Bool, plugin: String) async -> Result<Void, PluginControlError> {
        await duringSetEnabled?()
        let result = answer("\(enabled) \(plugin)", ())
        if let enableFailure { return .failure(enableFailure) }
        return result
    }

    func save(_ edit: PluginEdit, plugin: String) -> Result<Void, PluginControlError> {
        edits.append(edit)
        return answer("save \(plugin)", ())
    }

    func restart(_ plugin: String) { calls.append("restart \(plugin)") }
    func log(of _: String) -> [String] { ["一行"] }
}

private func info(enabled: Bool = true, state: PluginState = .off, problem: String? = nil, review: PluginReview? = nil,
                  actions: [PluginActionInfo] = [], parameters: [PluginParameter] = [],
                  values: [String: PluginValue] = [:], stored: Set<String> = [], agents: [String]? = nil, fingerprint: String? = nil) -> PluginInfo {
    SamplePlugins.plugin("p", "P", enabled: enabled, state: state, problem: problem, review: review,
                         actions: actions, parameters: parameters,
                         values: values, stored: stored, agents: agents, fingerprint: fingerprint)
}

private func parameter(_ key: String, _ type: PluginParameter.Kind = .string, required: Bool = false,
                       sensitive: Bool = false, multiple: Bool = false, defaultValue: PluginValue? = nil,
                       minimum: Double? = nil, maximum: Double? = nil, options: [String]? = nil) -> PluginParameter {
    PluginParameter(key: key, type: type, title: key, summary: "", required: required, sensitive: sensitive,
                    multiple: multiple, defaultValue: defaultValue, minimum: minimum, maximum: maximum, options: options)
}

private let now = Date(timeIntervalSince1970: 1_000_000)
private let act = PluginActionInfo(name: "a", summary: "", suggested: nil)
private let asked = PluginActionInfo(name: "b", summary: "", suggested: .ask)

struct PluginStatusTextTests {
    @Test("「插件」页排在「Agent 配置」与「Webhook 与定时」之间")
    @MainActor
    func pageOrder() {
        let pages = SettingsPage.allCases
        #expect(SettingsPage.plugins.title == "插件")
        #expect(pages.firstIndex(of: .plugins) == pages.firstIndex(of: .agentConfig).map { $0 + 1 })
        #expect(pages.firstIndex(of: .triggers) == pages.firstIndex(of: .plugins).map { $0 + 1 })
    }

    static let table: [(PluginInfo, String)] = [
        (info(enabled: false), "已关闭"),
        (info(enabled: false, state: .connected(services: 1)), "正在停止…"),
        (info(enabled: false, state: .needsConfig(missing: ["t"])), "还差 1 个必填参数"),
        (info(state: .needsConfig(missing: ["a", "b"])), "还差 2 个必填参数"),
        (info(), "正在启动…"),
        (info(state: .launched(at: now.addingTimeInterval(-3), lostAt: nil)), "正在启动…"),
        (info(state: .launched(at: now.addingTimeInterval(-30), lostAt: nil), actions: [act]), "已启动,还没接入"),
        (info(state: .launched(at: now.addingTimeInterval(-30), lostAt: nil)), "在运行,还没报过事"),
        (info(state: .connected(services: 1), actions: [act, asked]), "已接入 · 1 个工具"),
        (info(state: .connected(services: 1)), "已接入"),
        (info(state: .failed(PluginFailure(reason: "端口被占用", retryAt: now.addingTimeInterval(7.2), attempt: 2))),
         "退出了(端口被占用),8 秒后重启,第 2 次"),
        (info(state: .failed(PluginFailure(reason: "退了", retryAt: nil, attempt: 5))), "停下了:退了"),
        (info(enabled: false, review: .firstOpen), "没打开过"),
        (info(enabled: false, review: .commandsChanged), "要跑的命令变了,打开看一眼"),
        (info(problem: "仓库里没有它了"), "仓库里没有它了"),
    ]

    @Test("状态到文案", arguments: table)
    func text(plugin: PluginInfo, expected: String) {
        #expect(PluginStatusText.of(plugin, now: now).text == expected)
    }

    @Test func disconnectedSaysWhen() {
        let text = PluginStatusText.of(info(state: .launched(at: now, lostAt: now)), now: now).text
        #expect(text.wholeMatch(of: /断开了\(\d\d:\d\d\),进程还在/) != nil, "\(text)")
    }

    @Test("用不了又没开着的才收起来;靠字段认,不靠原因那句话")
    func setAside() {
        #expect(SamplePlugins.setAside("p", "P", reason: "随便什么原因").isSetAside)
        #expect(!info(enabled: false, problem: "plugin.json 读不出").isSetAside)
        let on = SamplePlugins.plugin("p", "P", state: .off, problem: "接不了", isUsable: false)
        #expect(!on.isSetAside)
        #expect(SamplePlugins.large.plugins.filter(\.isSetAside).count == 26)
    }

    @Test("加了超过五个只写个数")
    func addedManyWritesTheCount() {
        let five = PluginRepositoryChange(id: .folder("/x"), added: ["a", "b", "c", "d", "e"])
        #expect(PluginChangeText.notes(five).map(\.text) == ["加了:a、b、c、d、e"])
        #expect(PluginChangeText.notes(SamplePlugins.largeChange).first?.text == "加了 55 个插件")
    }

    @Test("没认可过或缺必填的,拨开关要先弹窗")
    func dialogBeforeEnabling() {
        #expect(info(review: .firstOpen).needsDialogToEnable)
        #expect(info(parameters: [parameter("t", required: true)]).needsDialogToEnable)
        #expect(!info(parameters: [parameter("t", required: true, sensitive: true)], stored: ["t"]).needsDialogToEnable)
        #expect(!info(parameters: [parameter("t", required: true, defaultValue: .string("x"))]).needsDialogToEnable)
    }
}

struct PluginDraftTests {
    @Test("空格子里的灰字:默认值、必填、可不填;敏感的默认值不写出来")
    @MainActor
    func prompts() {
        func prompt(_ parameter: PluginParameter) -> String {
            PluginParameterField(parameter: parameter, isStored: false,
                                 draft: .constant(PluginDraft(info(), defaultAgent: "main"))).prompt
        }
        #expect(prompt(parameter("a", defaultValue: .number(15))) == "15")
        #expect(prompt(parameter("a", required: true)) == "必填")
        #expect(prompt(parameter("a")) == "可不填")
        #expect(prompt(parameter("a", required: true, sensitive: true, defaultValue: .string("s"))) == "必填")
    }

    @Test("样例清单读得出参数:界面预览与出图靠它")
    func sampleParameters() {
        #expect(SamplePlugins.parameters.map(\.key).sorted() == ["channels", "interval", "token"])
    }

    private let parameters = [
        parameter("token", required: true, sensitive: true),
        parameter("every", .number, minimum: 5, maximum: 10),
        parameter("dir", .directory),
        parameter("tags", multiple: true),
        parameter("on", .boolean),
        parameter("kinds", multiple: true, options: ["a", "b"]),
    ]

    private func problems(_ draft: PluginDraft, stored: Set<String> = []) -> [String] {
        draft.problems(parameters, stored: stored, kind: { _ in nil })
    }

    @Test func listsOneProblemPerParameter() {
        var draft = PluginDraft(info(parameters: parameters), defaultAgent: "main")
        draft.texts = ["every": "99", "dir": "/nope", "tags": "x,y"]
        #expect(problems(draft) == ["token:必填", "every:要填 5 到 10 之间的数", "dir:这个文件夹不存在", "tags:单个值里不能有逗号"])
    }

    @Test("存着的密钥不用重填;清空了必填的就缺")
    func storedSecret() {
        var draft = PluginDraft(info(parameters: parameters, stored: ["token"]), defaultAgent: "main")
        #expect(problems(draft, stored: ["token"]).isEmpty)
        draft.cleared = ["token"]
        #expect(problems(draft, stored: ["token"]) == ["token:必填"])
        draft.secrets = ["token": "new"]
        #expect(problems(draft, stored: ["token"]).isEmpty)
        let edit = draft.edit(for: info(parameters: parameters), approving: false)
        #expect(edit.secrets == ["token": "new"])
        #expect(edit.cleared.isEmpty)
    }

    @Test("目录和文件写 ~/ 的,交上去之前展开")
    func expandsTilde() {
        let plugin = info(parameters: [parameter("dir", .directory), parameter("file", .file), parameter("text")])
        var draft = PluginDraft(plugin, defaultAgent: "main")
        draft.texts = ["dir": "~/a", "file": "~/b", "text": "~/c"]
        let home = NSHomeDirectory()
        #expect(draft.edit(for: plugin, approving: false).values
            == ["dir": .string(home + "/a"), "file": .string(home + "/b"), "text": .string("~/c")])
    }

    @Test("多值的目录一行一个,各自展开")
    func expandsEveryLine() {
        let plugin = info(parameters: [parameter("dirs", .directory, multiple: true)])
        var draft = PluginDraft(plugin, defaultAgent: "main")
        draft.texts = ["dirs": "~/a\n/b"]
        #expect(draft.edit(for: plugin, approving: false).values == ["dirs": .list([NSHomeDirectory() + "/a", "/b"])])
    }

    @Test("点了「更改」灰字说留空就不改,还能退回")
    func changingASecretCanBeUndone() {
        let token = parameter("t", required: true, sensitive: true)
        let plugin = info(parameters: [token], stored: ["t"])
        var draft = PluginDraft(plugin, defaultAgent: "main")
        draft.replacing = ["t"]
        draft.secrets = ["t": "typed"]
        let field = PluginParameterField(parameter: token, isStored: true, draft: .constant(draft))
        #expect(field.secretPrompt == "留空就不改")
        draft.keepStored("t")
        #expect(draft.replacing.isEmpty && draft.secrets.isEmpty)
        #expect(draft.edit(for: plugin, approving: false).secrets.isEmpty)
    }

    @Test func editCarriesTypedValuesAndNoSecretInValues() {
        let plugin = info(review: .firstOpen, parameters: parameters)
        var draft = PluginDraft(plugin, defaultAgent: "main")
        draft.secrets = ["token": "s"]
        draft.texts = ["every": " 7 ", "tags": "x\n\n y "]
        draft.chosen = ["kinds": ["b", "a"]]
        draft.reportInstruction = "  "
        let edit = draft.edit(for: plugin, approving: true)
        #expect(edit.values == ["every": .number(7), "tags": .list(["x", "y"]), "kinds": .list(["a", "b"])])
        #expect(edit.secrets == ["token": "s"])
        #expect(edit.reportInstruction == nil)
        #expect(edit.agents == ["main"])
        #expect(edit.approves == "sample-p")
    }

    @Test("主 Agent 只在头一次打开时预先勾上")
    func defaultAgent() {
        #expect(PluginDraft(info(review: .firstOpen), defaultAgent: "main").agents == ["main"])
        #expect(PluginDraft(info(review: .commandsChanged, agents: []), defaultAgent: "main").agents.isEmpty)
        #expect(PluginDraft(info(agents: []), defaultAgent: "main").agents.isEmpty)
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct PluginSettingsModelTests {
    @MainActor
    private final class Seen { var saving: Bool? }

    private let repository = PluginRepositoryInfo(id: .folder("/x"), title: "x", commit: nil,
                                                  plugins: [info(enabled: false, stored: ["a", "b"], agents: ["main", "desktop"])])

    @Test func toggleFailureSpringsBackWithReason() async {
        let model = PluginSettingsModel(plugins: FakePlugins([repository], failure: "起不来"))
        await model.refresh()
        await model.setEnabled(true, plugin: "p")
        #expect(model.rowErrors == ["p": "起不来"])
        #expect(!model.isOn(repository.plugins[0]))
        #expect(model.switching.isEmpty)
    }

    @Test func saveReportsFailureAndSuccess() async {
        let edit = PluginEdit(values: [:], agents: [])
        let failing = PluginSettingsModel(plugins: FakePlugins(failure: "写不进"))
        #expect(await failing.save(edit, plugin: "p") == "写不进")
        #expect(!failing.saving)
        let fake = FakePlugins()
        #expect(await PluginSettingsModel(plugins: fake).save(edit, plugin: "p") == nil)
        #expect(await fake.edits == [edit])
    }

    @Test("缺参数时拨开关弹出的那张:存好接着打开")
    func saveThenEnable() async {
        let fake = FakePlugins()
        #expect(await PluginSettingsModel(plugins: fake).saveAndEnable(PluginEdit(values: [:], agents: []), plugin: "p") == nil)
        #expect(await fake.calls == ["save p", "true p"])
    }

    @Test("存不上就不去打开;打开失败时说参数已经存了")
    func saveThenEnableFailures() async {
        let edit = PluginEdit(values: [:], agents: [])
        let unsaved = FakePlugins(failure: "写不进")
        #expect(await PluginSettingsModel(plugins: unsaved).saveAndEnable(edit, plugin: "p") == "写不进")
        #expect(await unsaved.calls == ["save p"])
        let unopened = FakePlugins(enableFailure: "起不来")
        let reason = await PluginSettingsModel(plugins: unopened).saveAndEnable(edit, plugin: "p")
        #expect(reason == "参数已经存好了,没打开成:起不来")
        #expect(await unopened.edits == [edit])
    }

    @Test func confirmButtonTitle() {
        #expect(PluginDialog.confirmTitle(review: .firstOpen, enables: true) == "打开")
        #expect(PluginDialog.confirmTitle(review: nil, enables: true) == "保存并打开")
        #expect(PluginDialog.confirmTitle(review: nil, enables: false) == "保存")
    }

    @Test func updateAndRemoveLeaveNotes() async {
        let model = PluginSettingsModel(plugins: FakePlugins([repository]))
        await model.update(repository.id)
        #expect(model.notes[repository.id] == [PluginNote(text: "加了:slack")])
        await model.remove(repository.id)
        #expect(model.notes[repository.id] == nil)
        let failing = PluginSettingsModel(plugins: FakePlugins(failure: "删不掉"))
        await failing.remove(repository.id)
        #expect(failing.notes[repository.id] == [PluginNote(text: "删不掉", isFailure: true)])
        await failing.update(repository.id)
        #expect(failing.notes[repository.id] == [PluginNote(text: "删不掉", isFailure: true)])
        #expect(failing.busy.isEmpty)
    }

    @Test("存和打开两步都算在保存里")
    func savingCoversBothSteps() async {
        let fake = FakePlugins()
        let model = PluginSettingsModel(plugins: fake)
        let seen = Seen()
        await fake.onSetEnabled { await MainActor.run { seen.saving = model.saving } }
        _ = await model.saveAndEnable(PluginDraft(info(), defaultAgent: "main").edit(for: info(), approving: false), plugin: "p")
        #expect(seen.saving == true)
        #expect(!model.saving)
    }

    @Test("后台说变了就重读")
    func refreshesOnChange() async {
        let fake = FakePlugins([repository])
        let model = PluginSettingsModel(plugins: fake)
        let watching = Task { await model.watch() }
        defer { watching.cancel() }
        #expect(await TestWaits.untilOnMain { !model.repositories.isEmpty })
        await fake.publish([])
        #expect(await TestWaits.untilOnMain { model.repositories.isEmpty })
    }

    @Test func restartAndLog() async {
        let fake = FakePlugins()
        let model = PluginSettingsModel(plugins: fake)
        await model.restart("p")
        #expect(await fake.calls == ["restart p"])
        #expect(await model.log(of: "p") == ["一行"])
    }

    @Test func addKeepsAddressOnFailure() async {
        let form = AddRepositoryForm(model: PluginSettingsModel(plugins: FakePlugins(failure: "拉不到")))
        form.address = " a/b "
        form.submit()
        await form.settled()
        #expect(form.failure == "拉不到")
        #expect(form.address == " a/b ")
        #expect(!form.isPulling)
    }

    @Test func addListsWhatCameIn() async {
        let fake = FakePlugins()
        let form = AddRepositoryForm(model: PluginSettingsModel(plugins: fake))
        form.address = "a/b"
        form.submit()
        await form.settled()
        #expect(form.added?.added == ["slack"])
        #expect(await fake.calls == ["add a/b"])
    }

    @Test("取消之后晚到的结果不理")
    func cancelledAddIsIgnored() async {
        let form = AddRepositoryForm(model: PluginSettingsModel(plugins: FakePlugins(failure: "晚了")))
        form.address = "a/b"
        form.submit()
        form.cancel()
        await form.settled()
        #expect(form.failure == nil)
        #expect(!form.isPulling)
    }

    @Test("同一个原因超过三个的合成一行,名字点开才看")
    func manySkippedAreGrouped() {
        let skipped = ["d": "别处", "a": "别处", "c": "别处", "b": "别处", "z": "重名", "y": "重名", "x": "重名"]
        let notes = PluginChangeText.notes(PluginRepositoryChange(id: .folder("/x"), skipped: skipped))
        #expect(notes == [PluginNote(text: "跳过了 x、y、z:重名"),
                          PluginNote(text: "另有 4 个跳过了:别处", names: ["a", "b", "c", "d"])])
    }

    @Test("几十个插件的仓库,移除时只写个数")
    func removingManyWritesTheCount() {
        let text = PluginChangeText.removal(SamplePlugins.large, agentTitle: PluginAgentChoice.title(of:))
        #expect(text.hasPrefix("会停掉 这 55 个插件,把它们的插件目录移进废纸篓,删掉它们的参数。"))
    }

    @Test("弹窗开着时清单变了,认得出")
    func noticesTheManifestMoved() async {
        let shown = info(review: .firstOpen)
        let same = PluginSettingsModel(plugins: FakePlugins([repo(shown)]))
        await same.refresh()
        #expect(!same.changedSinceOpened(shown))
        let moved = PluginSettingsModel(plugins: FakePlugins([repo(info(review: .firstOpen, fingerprint: "new"))]))
        await moved.refresh()
        #expect(moved.changedSinceOpened(shown))
    }

    private func repo(_ plugin: PluginInfo) -> PluginRepositoryInfo {
        PluginRepositoryInfo(id: .folder("/x"), title: "x", commit: nil, plugins: [plugin])
    }

    @Test func changeAndRemovalWording() {
        let change = PluginRepositoryChange(id: .folder("/x"), skipped: ["b": "重名"], paused: ["a"])
        #expect(PluginChangeText.notes(change).map(\.text) == ["要跑的命令变了,先关上等你看一眼:a", "跳过了 b:重名"])
        #expect(PluginChangeText.notes(PluginRepositoryChange(id: .folder("/x"))).map(\.text) == ["没有变化。"])
        #expect(PluginChangeText.removal(repository, agentTitle: PluginAgentChoice.title(of:)) == """
        会停掉 P,把它的插件目录移进废纸篓,删掉它的参数和钥匙串里的 2 个密钥。
        这些 agent 会用不了它:desktop、主 Agent。
        不会动这个文件夹:/x
        """)
    }
}

/// 「打开」不能被回车触发:弹出真的弹窗,往里送一下回车
@MainActor
@Suite("插件弹窗的确认键", .serialized, .windowTurn, .timeLimit(.minutes(1)))
struct PluginConfirmKeyTests {
    @MainActor
    private final class Presses { var count = 0 }

    private struct Host: View {
        let confirmsOnReturn: Bool
        var failure: String?
        let presses: Presses
        @State private var shown = true

        var body: some View {
            Color.clear.sheet(isPresented: $shown) {
                EditorFrame(title: "t", isSaving: false, problems: [], cancel: {}, save: { presses.count += 1 },
                            confirmTitle: "打开", confirmsOnReturn: confirmsOnReturn, failure: failure) { Text("x") }
                    .frame(width: 400, height: 300)
            }
        }
    }

    @Test(arguments: [true, false])
    func returnKey(confirmsOnReturn: Bool) async throws {
        try await pressReturn(confirmsOnReturn: confirmsOnReturn, failure: nil, expected: confirmsOnReturn ? 1 : 0)
    }

    @Test("上一次没做成,确认键还能再点")
    func failureDoesNotLockConfirm() async throws {
        try await pressReturn(confirmsOnReturn: true, failure: "没打开成", expected: 1)
    }

    private func pressReturn(confirmsOnReturn: Bool, failure: String?, expected: Int) async throws {
        _ = NSApplication.shared
        let presses = Presses()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Host(confirmsOnReturn: confirmsOnReturn, failure: failure,
                                                          presses: presses))
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        #expect(await TestWaits.untilOnMain { window.attachedSheet != nil })
        let sheet = try #require(window.attachedSheet)
        try await Task.sleep(for: .seconds(1)) // 弹窗里的按钮挂好:外面没有信号可等
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                  windowNumber: sheet.windowNumber, context: nil, characters: "\r",
                                                  charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        _ = sheet.performKeyEquivalent(with: event)
        try await Task.sleep(for: .milliseconds(300))
        #expect(presses.count == expected)
    }
}
