import Testing
@testable import Vela

/// 输入框的「/ 与 $ 弹窗」:触发识别、模糊评分与过滤、默认选中、选中后改写输入框的文字(照 ZCode 的 promptInputTriggers)
@Suite("输入框命令弹窗·触发与过滤", .timeLimit(.minutes(5)))
struct ComposerTriggersTests {
    @Test("行首或空白之后的 / 与 $ 触发,查询串是光标前不含空白与触发字符的那段")
    func detectsTrigger() {
        #expect(ComposerTriggers.active(beforeCursor: "/") == ActiveComposerTrigger(trigger: .command, query: ""))
        #expect(ComposerTriggers.active(beforeCursor: "/ne") == ActiveComposerTrigger(trigger: .command, query: "ne"))
        #expect(ComposerTriggers.active(beforeCursor: "帮我 $pd") == ActiveComposerTrigger(trigger: .skill, query: "pd"))
        #expect(ComposerTriggers.active(beforeCursor: "第一行\n/eff") == ActiveComposerTrigger(trigger: .command, query: "eff"))
    }

    @Test("¥、￥ 与全角 ＄ 都归一为 $")
    func normalizesSkillAliases() {
        for alias in ["¥", "￥", "＄"] {
            #expect(ComposerTriggers.active(beforeCursor: "\(alias)ab")?.trigger == .skill, "\(alias)")
        }
    }

    @Test("不触发:紧贴在字后面、查询里有空白、光标前是别的触发字符、@ 与 # 不归这里")
    func rejectsNonTriggers() {
        #expect(ComposerTriggers.active(beforeCursor: "a/b") == nil)
        #expect(ComposerTriggers.active(beforeCursor: "价格$5") == nil)
        #expect(ComposerTriggers.active(beforeCursor: "/new ") == nil)
        #expect(ComposerTriggers.active(beforeCursor: "/a/b") == nil)
        #expect(ComposerTriggers.active(beforeCursor: "@me") == nil)
        #expect(ComposerTriggers.active(beforeCursor: "#tag") == nil)
        #expect(ComposerTriggers.active(beforeCursor: "") == nil)
    }

    @Test("签名区分触发字符与查询")
    func signature() {
        #expect(ActiveComposerTrigger(trigger: .command, query: "a").signature == "/:a")
        #expect(ActiveComposerTrigger(trigger: .skill, query: "a").signature == "$:a")
    }

    @Test("评分:前缀 < 子串 < 子序列,对不上是 nil;空查询是 0;不分大小写")
    func scoring() {
        #expect(ComposerTriggers.score("new", query: "") == 0)
        #expect(ComposerTriggers.score("new", query: "ne") == 1)
        #expect(ComposerTriggers.score("renew", query: "new") == 102)
        #expect(ComposerTriggers.score("settings", query: "sts")! >= 200)
        #expect(ComposerTriggers.score("new", query: "x") == nil)
        #expect(ComposerTriggers.score("PDF", query: "pd") == 1)
    }

    private func item(_ name: String, _ detail: String = "") -> ComposerSuggestion {
        ComposerSuggestion(action: .skill(name), title: "$" + name, detail: detail, matchName: name)
    }

    @Test("名字优先于说明;过滤按分数排,同分按原来的次序")
    func filterOrdersByScore() {
        let items = [item("alpha", "处理 pdf"), item("pdf-tools"), item("beta")]
        #expect(ComposerTriggers.filter(items, query: "pdf").map(\.matchName) == ["pdf-tools", "alpha"])
        #expect(ComposerTriggers.filter(items, query: "").map(\.matchName) == ["alpha", "pdf-tools", "beta"])
    }

    @Test("分组顺序不变:/ 出命令再出 Skills,$ 只出 Skills;没候选的组不出")
    func sectionsKeepOrder() {
        let catalog = ComposerCatalog(commands: [item("new")], skills: [item("notes")])
        let slash = ComposerTriggers.sections(for: ActiveComposerTrigger(trigger: .command, query: "n"), catalog: catalog)
        #expect(slash.map(\.kind) == [.commands, .skills])
        let dollar = ComposerTriggers.sections(for: ActiveComposerTrigger(trigger: .skill, query: ""), catalog: catalog)
        #expect(dollar.map(\.kind) == [.skills])
        let none = ComposerTriggers.sections(for: ActiveComposerTrigger(trigger: .command, query: "zzz"), catalog: catalog)
        #expect(none.isEmpty)
    }

    @Test("没有 skill 时 Skills 组给一句提示(只在查询为空时),提示不是候选")
    func emptySkillsHint() {
        let catalog = ComposerCatalog(commands: [item("new")], skills: [], skillsHint: "还没有 skill")
        let sections = ComposerTriggers.sections(for: ActiveComposerTrigger(trigger: .skill, query: ""), catalog: catalog)
        #expect(sections.count == 1)
        #expect(sections[0].hint == "还没有 skill")
        #expect(sections[0].items.isEmpty)
        #expect(ComposerTriggers.sections(for: ActiveComposerTrigger(trigger: .skill, query: "x"), catalog: catalog).isEmpty)
    }

    @Test("默认选中全局最佳项(跨组)")
    func bestIndexAcrossSections() {
        let flat = [item("stop"), item("settings"), item("skills"), item("sk-notes")]
        #expect(ComposerTriggers.bestIndex(in: flat, query: "sk") == 2)
        #expect(ComposerTriggers.bestIndex(in: flat, query: "") == 0)
    }

    @Test("换掉 token:光标后只吞掉与候选对得上的那截;裸触发符不吞后面的字")
    func replaceToken() {
        let skill = ComposerTriggers.replacing(before: "看看 $pd", after: "f文件", with: "$pdf ", candidate: "pdf")
        #expect(skill?.text == "看看 $pdf 文件")
        #expect(skill?.cursor == "看看 $pdf ".utf16.count)
        let bare = ComposerTriggers.replacing(before: "$", after: "正文", with: "$notes ", candidate: "notes")
        #expect(bare?.text == "$notes 正文")
        let command = ComposerTriggers.replacing(before: "先 /ne", after: "", with: "", candidate: "new")
        #expect(command?.text == "先 ")
        #expect(command?.cursor == 2)
        #expect(ComposerTriggers.replacing(before: "没有触发", after: "", with: "", candidate: "new") == nil)
    }
}

/// 弹窗的开合、键盘高亮与 Esc 签名(照 ZCode 的 SlashCommandPlugin)
@Suite("输入框命令弹窗·状态", .timeLimit(.minutes(5)))
struct ComposerMenuStateTests {
    private func item(_ name: String) -> ComposerSuggestion {
        ComposerSuggestion(action: .skill(name), title: "$" + name, detail: "", matchName: name)
    }

    private var catalog: ComposerCatalog { ComposerCatalog(commands: [item("new"), item("stop")], skills: [item("notes")]) }

    @Test("打出 / 就开,默认选中最佳项;删掉触发符就关")
    func opensAndCloses() {
        var state = ComposerMenuState()
        state.update(beforeCursor: "/st") { catalog }
        #expect(state.isOpen)
        #expect(state.selected?.matchName == "stop")
        state.update(beforeCursor: "") { catalog }
        #expect(!state.isOpen)
    }

    @Test("目录只在弹出时读一次,开着期间打字不重读")
    func catalogReadOncePerOpen() {
        var state = ComposerMenuState()
        var reads = 0
        state.update(beforeCursor: "/") { reads += 1; return catalog }
        state.update(beforeCursor: "/n") { reads += 1; return catalog }
        #expect(reads == 1)
        state.update(beforeCursor: "") { reads += 1; return catalog }
        state.update(beforeCursor: "/") { reads += 1; return catalog }
        #expect(reads == 2)
    }

    @Test("上下键在候选间移动,到头不绕")
    func movesClamped() {
        var state = ComposerMenuState()
        state.update(beforeCursor: "/") { catalog }
        #expect(state.highlighted == 0)
        state.move(by: -1)
        #expect(state.highlighted == 0)
        state.move(by: 1)
        state.move(by: 1)
        state.move(by: 1)
        #expect(state.highlighted == 2)
        #expect(state.selected?.matchName == "notes")
    }

    @Test("Esc 关掉后同一个查询不再弹,查询变了才重新弹")
    func escapeRemembersSignature() {
        var state = ComposerMenuState()
        state.update(beforeCursor: "/n") { catalog }
        state.dismiss()
        #expect(!state.isOpen)
        state.update(beforeCursor: "/n") { catalog }
        #expect(!state.isOpen)
        state.update(beforeCursor: "/ne") { catalog }
        #expect(state.isOpen)
    }

    @Test("失焦关闭并忘掉 Esc 签名")
    func blurCloses() {
        var state = ComposerMenuState()
        state.update(beforeCursor: "/n") { catalog }
        state.dismiss()
        state.blur()
        state.update(beforeCursor: "/n") { catalog }
        #expect(state.isOpen)
        state.blur()
        #expect(!state.isOpen)
    }

    @Test("候选全集换了(后台读完 skill):高亮留在原来那条上;那条没了才回最佳项")
    func replaceCatalogKeepsHighlight() {
        var state = ComposerMenuState()
        state.update(beforeCursor: "/") { catalog }
        state.move(by: 1)
        #expect(state.selected?.matchName == "stop")
        state.replaceCatalog(ComposerCatalog(commands: [item("new"), item("stop")], skills: [item("notes"), item("extra")]))
        #expect(state.selected?.matchName == "stop")
        state.replaceCatalog(ComposerCatalog(commands: [item("new")], skills: []))
        #expect(state.selected?.matchName == "new")
    }

    @Test("查不到候选:弹窗不开,没有可选的")
    func noCandidates() {
        var state = ComposerMenuState()
        state.update(beforeCursor: "/zzz") { catalog }
        #expect(!state.isOpen)
        #expect(state.selected == nil)
    }
}
