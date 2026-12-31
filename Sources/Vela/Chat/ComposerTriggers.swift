import Foundation

/// 输入框命令弹窗的触发字符:`/` 出命令与 skill,`$` 只出 skill
enum ComposerTrigger: String, Equatable, Sendable {
    case command = "/"
    case skill = "$"
}

/// 光标前正在打的那个 token:触发字符加查询串
struct ActiveComposerTrigger: Equatable, Sendable {
    let trigger: ComposerTrigger
    let query: String

    /// Esc 关掉时记下的签名:触发字符与查询都算进去,两种触发同名查询不会互相压住(照 ZCode)
    var signature: String { "\(trigger.rawValue):\(query)" }
}

/// 弹窗里的一条候选:命令、skill,或选中 /resume 后列出的一段旧对话
struct ComposerSuggestion: Identifiable, Equatable, Sendable {
    enum Action: Equatable, Sendable {
        case command(ComposerCommand)
        case skill(String)
        /// 一段旧对话(那本旧账最新一段的会话 id)
        case conversation(String)
    }

    let action: Action
    /// 行上显示的名字(/new、$name、/effort low)
    let title: String
    /// 一句说明
    let detail: String
    /// 拿来与查询比对的名字(不带触发字符)
    let matchName: String
    /// 当前生效的那一档(/effort 的几条里标出来)
    var isCurrent = false

    /// 列表行的身份:旧对话按会话号(两段的第一句可能相同),其余按名字
    var id: String {
        if case .conversation(let id) = action { return "resume:" + id }
        return title
    }
}

/// 弹窗的一组
struct ComposerSection: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case commands, skills, conversations }

    let kind: Kind
    var items: [ComposerSuggestion]
    /// 空态提示(没有 skill 时给一句);不是候选,选不中
    var hint: String?

    /// 还在读:画骨架屏,`hint` 那一句给读屏念
    var isLoading: Bool { hint == ComposerCommands.loadingSkillsHint || hint == ComposerCommands.loadingResumesHint }

    var title: String {
        switch kind {
        case .commands: "命令"
        case .skills: "Skills"
        case .conversations: "旧对话"
        }
    }
}

/// 弹出那一刻读到的候选全集;开着期间不重读
struct ComposerCatalog: Equatable, Sendable {
    var commands: [ComposerSuggestion]
    var skills: [ComposerSuggestion]
    /// 一个 skill 都没有时 Skills 组里的提示
    var skillsHint: String?
}

/// 触发识别、模糊过滤、默认选中与改写文字(照 ZCode 的 promptInputTriggers.ts)。纯逻辑,单测在 ComposerTriggersTests
enum ComposerTriggers {
    /// 查询串里不能有的字符(遇到就断开):照 ZCode 的 ACTIVE_TRIGGER_RE,加上全角 `＄`
    private static let breakers: Set<Character> = ["/", "@", "$", "#", "¥", "￥", "＄"]
    /// 归一为 `$` 的写法:部分键盘与输入法打出的是 ¥、￥ 或全角 ＄
    private static let skillAliases: Set<Character> = ["$", "¥", "￥", "＄"]

    /// 光标前的文字 → 正在打的触发 token。触发字符要在行首或空白之后,查询串不含空白与触发字符
    static func active(beforeCursor text: String) -> ActiveComposerTrigger? {
        var query: [Character] = []
        var index = text.endIndex
        while index > text.startIndex {
            let previous = text.index(before: index)
            let char = text[previous]
            if char.isWhitespace { return nil }
            if breakers.contains(char) {
                let boundaryOK = previous == text.startIndex || text[text.index(before: previous)].isWhitespace
                guard boundaryOK else { return nil }
                let trigger: ComposerTrigger?
                if char == "/" { trigger = .command } else if skillAliases.contains(char) { trigger = .skill } else { trigger = nil }
                return trigger.map { ActiveComposerTrigger(trigger: $0, query: String(query.reversed())) }
            }
            query.append(char)
            index = previous
        }
        return nil
    }

    /// 模糊评分(越小越好,nil = 对不上):前缀 < 子串(100 起)< 子序列(200 起)。照 ZCode 的 scoreFuzzyMatch
    static func score(_ text: String, query: String) -> Int? {
        let text = Array(text.trimmingCharacters(in: .whitespaces).lowercased())
        let query = Array(query.trimmingCharacters(in: .whitespaces).lowercased())
        guard !text.isEmpty else { return nil }
        guard !query.isEmpty else { return 0 }
        if text.starts(with: query) { return text.count - query.count }
        if let offset = firstOffset(of: query, in: text) { return 100 + offset }
        var score = 200
        var start = 0
        for char in query {
            guard let found = text[start...].firstIndex(of: char) else { return nil }
            score += found - start
            start = found + 1
        }
        return score + (text.count - query.count)
    }

    /// 一条候选的分数:名字优先,说明加 250(照 ZCode)
    static func score(_ suggestion: ComposerSuggestion, query: String) -> Int? {
        let byName = score(suggestion.matchName, query: query)
        let byDetail = score(suggestion.detail, query: query).map { $0 + 250 }
        return [byName, byDetail].compactMap { $0 }.min()
    }

    /// 过滤并按分数排(同分保持原次序);空查询原样返回
    static func filter(_ items: [ComposerSuggestion], query: String) -> [ComposerSuggestion] {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return items }
        return items.enumerated()
            .compactMap { index, item in score(item, query: query).map { (index, $0, item) } }
            .sorted { ($0.1, $0.0) < ($1.1, $1.0) }
            .map(\.2)
    }

    /// 弹窗的分组:`/` 是命令、Skills 两组,`$` 只有 Skills;组的先后不随分数变,过滤后空了的组不出。
    /// 一个 skill 都没有且还没打查询时,Skills 组只带一句提示
    static func sections(for active: ActiveComposerTrigger, catalog: ComposerCatalog) -> [ComposerSection] {
        var sections: [ComposerSection] = []
        if active.trigger == .command {
            let commands = filter(catalog.commands, query: active.query)
            if !commands.isEmpty { sections.append(ComposerSection(kind: .commands, items: commands)) }
        }
        let skills = filter(catalog.skills, query: active.query)
        if !skills.isEmpty {
            sections.append(ComposerSection(kind: .skills, items: skills))
        } else if catalog.skills.isEmpty, active.query.isEmpty, let hint = catalog.skillsHint {
            sections.append(ComposerSection(kind: .skills, items: [], hint: hint))
        }
        return sections
    }

    /// 选中 /resume 后的旧对话列表:还在读、一段都没有、过滤后对不上,各给一句提示
    static func pickerSection(_ picker: ComposerPicker) -> ComposerSection {
        guard let rows = picker.rows else {
            return ComposerSection(kind: .conversations, items: [], hint: ComposerCommands.loadingResumesHint)
        }
        guard !rows.isEmpty else { return ComposerSection(kind: .conversations, items: [], hint: ComposerCommands.noResumesHint) }
        let items = filter(rows, query: picker.query)
        return ComposerSection(kind: .conversations, items: items, hint: items.isEmpty ? ComposerCommands.noMatchingResumesHint : nil)
    }

    /// 全局最佳项在拉平后的候选里排第几(空查询选第一条)
    static func bestIndex(in flat: [ComposerSuggestion], query: String) -> Int {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return 0 }
        var best = 0
        var bestScore = Int.max
        for (index, item) in flat.enumerated() {
            if let value = score(item, query: query), value < bestScore {
                bestScore = value
                best = index
            }
        }
        return best
    }

    /// 选中后的文字:光标前的 token 换成 `insert`(命令传空串 = 删掉 token)。光标后紧贴的字只吞掉与候选
    /// 「还没打的后半截」对得上的那段(`/ne|w` 吞掉 w),裸触发符不吞后面的正文(照 ZCode)。
    /// `cursor` 是改写后光标的位置(UTF-16,给 NSTextView 用);光标前没有触发 token 时返回 nil
    static func replacing(before: String, after: String, with insert: String, candidate: String) -> (text: String, cursor: Int)? {
        guard let active = active(beforeCursor: before) else { return nil }
        let prefix = String(before.dropLast(active.query.count + 1))
        let suffix = String(after.dropFirst(tailLength(active, after: after, candidate: candidate)))
        return (prefix + insert + suffix, (prefix + insert).utf16.count)
    }

    /// 光标后要一并吞掉的字数(照 ZCode 的 getActivePromptInputTokenTailLength)
    static func tailLength(_ active: ActiveComposerTrigger, after: String, candidate: String) -> Int {
        guard !active.query.isEmpty, candidate.lowercased().hasPrefix(active.query.lowercased()) else { return 0 }
        let tail = after.prefix { !$0.isWhitespace && !breakers.contains($0) }
        let expected = candidate.dropFirst(active.query.count)
        guard !tail.isEmpty, !expected.isEmpty else { return 0 }
        let length = min(tail.count, expected.count)
        return expected.lowercased().hasPrefix(tail.prefix(length).lowercased()) ? length : 0
    }

    private static func firstOffset(of needle: [Character], in haystack: [Character]) -> Int? {
        guard needle.count <= haystack.count else { return nil }
        return (0...(haystack.count - needle.count)).first { haystack[$0..<($0 + needle.count)].elementsEqual(needle) }
    }
}

/// 选中 /resume 后弹窗原地换成的旧对话列表(两步选择,ADR-0032 修订)
struct ComposerPicker: Equatable, Sendable {
    /// 进列表那一刻光标前的文字(以 `/resume` 结尾):之后光标前的文字以它开头,多出来的就是过滤串;不以它开头就退出列表
    let anchor: String
    /// 各段旧对话;nil = 还在后台读
    var rows: [ComposerSuggestion]?
    var query = ""
}

/// 弹窗的开合、候选与键盘高亮(照 ZCode 的 SlashCommandPlugin)。按键都从这里进,逻辑单测在 ComposerMenuStateTests
struct ComposerMenuState: Equatable {
    private(set) var active: ActiveComposerTrigger?
    /// 选中 /resume 后的旧对话列表(nil = 普通的命令与 skill 列表)
    private(set) var picker: ComposerPicker?
    private(set) var sections: [ComposerSection] = []
    /// 高亮在拉平后的第几条候选
    private(set) var highlighted = 0
    /// Esc 关掉时的签名:查询变了才重新弹
    private var dismissedSignature: String?
    /// 这一次弹出读到的候选全集;关了就扔,下次弹出现读
    private var catalog: ComposerCatalog?

    /// 有东西可显示(候选或空态提示)才算开着
    var isOpen: Bool { active != nil && !sections.isEmpty }
    var candidates: [ComposerSuggestion] { sections.flatMap(\.items) }
    var selected: ComposerSuggestion? {
        let all = candidates
        return isOpen && all.indices.contains(highlighted) ? all[highlighted] : nil
    }

    /// 光标前的文字变了(打字、挪光标)。`load` 只在弹出那一刻调用
    mutating func update(beforeCursor text: String, load: () -> ComposerCatalog) {
        if var picker {
            if text.hasPrefix(picker.anchor) {
                picker.query = String(text.dropFirst(picker.anchor.count)).trimmingCharacters(in: .whitespaces)
                showPicker(picker)
                return
            }
            self.picker = nil // 删回 /resume 之前、光标挪到前面:退出列表,按光标前的文字重算
            active = nil
        }
        guard let next = ComposerTriggers.active(beforeCursor: text) else {
            close(forgetting: true)
            return
        }
        if let dismissedSignature, dismissedSignature != next.signature { self.dismissedSignature = nil }
        if dismissedSignature == next.signature {
            close(forgetting: false)
            return
        }
        guard next != active else { return }
        let catalog = self.catalog ?? load()
        self.catalog = catalog
        active = next
        sections = ComposerTriggers.sections(for: next, catalog: catalog)
        highlighted = ComposerTriggers.bestIndex(in: candidates, query: next.query)
    }

    /// 弹窗开着时候选全集变了(后台读完 skill 库):按当前查询重排,高亮留在原来那条上,那条没了才回最佳项;关着时什么都不做
    mutating func replaceCatalog(_ catalog: ComposerCatalog) {
        guard let active else { return }
        let previous = selected?.id
        self.catalog = catalog
        guard picker == nil else { return } // 在旧对话列表里:命令表换了也不动列表,退回时用新的
        sections = ComposerTriggers.sections(for: active, catalog: catalog)
        highlighted = candidates.firstIndex { $0.id == previous }
            ?? ComposerTriggers.bestIndex(in: candidates, query: active.query)
    }

    /// 上下键:在候选间移动,到头停住(照 ZCode)
    mutating func move(by delta: Int) {
        let count = candidates.count
        guard count > 0 else { return }
        highlighted = min(max(highlighted + delta, 0), count - 1)
    }

    /// 指针悬停高亮
    mutating func highlight(_ suggestion: ComposerSuggestion) {
        if let index = candidates.firstIndex(of: suggestion) { highlighted = index }
    }

    /// 选中 /resume:弹窗原地换成旧对话列表。`anchor` 是此刻光标前的文字,`rows` 为 nil 表示还在读
    mutating func openPicker(anchor: String, rows: [ComposerSuggestion]?) {
        guard active != nil else { return }
        showPicker(ComposerPicker(anchor: anchor, rows: rows))
    }

    /// 旧对话读完了:在列表里就换上(高亮留在原来那条上)
    mutating func replacePickerRows(_ rows: [ComposerSuggestion]) {
        guard var picker else { return }
        let previous = selected?.id
        picker.rows = rows
        showPicker(picker)
        if let previous, let index = candidates.firstIndex(where: { $0.id == previous }) { highlighted = index }
    }

    private mutating func showPicker(_ picker: ComposerPicker) {
        self.picker = picker
        sections = [ComposerTriggers.pickerSection(picker)]
        highlighted = ComposerTriggers.bestIndex(in: candidates, query: picker.query)
    }

    /// Esc:在旧对话列表里先退回命令列表(高亮回到 /resume);否则收起并记下签名
    mutating func dismiss() {
        if picker != nil {
            picker = nil
            if let active, let catalog {
                sections = ComposerTriggers.sections(for: active, catalog: catalog)
                highlighted = candidates.firstIndex { $0.action == .command(.resume) }
                    ?? ComposerTriggers.bestIndex(in: candidates, query: active.query)
            }
            return
        }
        dismissedSignature = active?.signature
        close(forgetting: false)
    }

    /// 失焦:收起,忘掉 Esc 签名
    mutating func blur() {
        close(forgetting: true)
    }

    private mutating func close(forgetting: Bool) {
        if forgetting { dismissedSignature = nil }
        picker = nil
        active = nil
        sections = []
        highlighted = 0
        catalog = nil
    }
}
