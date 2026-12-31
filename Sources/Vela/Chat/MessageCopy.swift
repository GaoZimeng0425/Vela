import AppKit
import cmark_gfm
import cmark_gfm_extensions
import Session
import StatusSurface
import SwiftUI

/// 往剪贴板写的一步:纯文本口味必有,富文本口味有就一起放(贴到备忘录、邮件里带格式,贴到终端、
/// 编辑器里是 Markdown 原文;ADR-0059 第一批)。抽成可换的闭包:测试换成年表的,不碰用户真的剪贴板。
/// 与主 Agent 打字时「写了再还原」的那套(ComputerUse 的 Pasteboard)无关,不复用。
typealias MessageClipboardWriter = (_ plain: String, _ rich: NSAttributedString?) -> Void

@MainActor
enum MessageClipboard {
    static var write: MessageClipboardWriter = { plain, rich in
        let pasteboard = NSPasteboard.general
        var rtfData: Data?
        if let rich {
            rtfData = try? rich.data(from: NSRange(location: 0, length: rich.length),
                                     documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        }
        pasteboard.declareTypes(rtfData == nil ? [.string] : [.rtf, .string], owner: nil)
        if let rtfData { pasteboard.setData(rtfData, forType: .rtf) }
        pasteboard.setString(plain, forType: .string)
    }
}

/// 一条消息上复制以外的动作(ADR-0059 第三批):处理都在窗口控制器与组装根,视图只接线。
/// 哪一路没接(测试、界面预览),菜单里就不出那一项
@MainActor
struct ChatMessageActions {
    /// 把这句话填回输入框(用户的话)
    var refill: (@MainActor (String) -> Void)?
    /// 把这一轮的原话再发一次(回复)
    var answerAgain: (@MainActor (String) -> Void)?
    /// 念这条回复(念的是去掉 Markdown 标记的那一句)
    var speak: (@MainActor (String) -> Void)?
    /// 在访达中显示这场对话的会话记录
    var showRecord: (@MainActor () -> Void)?
    /// 从这一轮之后另开一条对话(ADR-0059 第四批):参数是那条回复的事件序号,分叉点按它找
    var fork: (@MainActor (Int) -> Void)?

    init(refill: (@MainActor (String) -> Void)? = nil, answerAgain: (@MainActor (String) -> Void)? = nil,
         speak: (@MainActor (String) -> Void)? = nil, showRecord: (@MainActor () -> Void)? = nil,
         fork: (@MainActor (Int) -> Void)? = nil) {
        self.refill = refill
        self.answerAgain = answerAgain
        self.speak = speak
        self.showRecord = showRecord
        self.fork = fork
    }
}

/// 一条消息的动作:复制,加上接了的几样(填回输入框、再答一遍、朗读这条、在会话记录中查看、从这里另开一条对话,
/// ADR-0059 第三、四批)。按钮悬停才出,列表里最后一条写完的常显;正在写的回复、只带附件没打字的话不出。
/// 整条消息的右键菜单里是全部动作,「⋯」里是复制以外的(`ChatRow` 接线)
@MainActor
struct MessageActions {
    /// 不等悬停就出:列表里最后一条写完的那条
    var pinned = false
    /// 写剪贴板的一步,可换;默认写 NSPasteboard.general
    var write: MessageClipboardWriter = MessageClipboard.write
    /// 下面五样哪一路是 nil,菜单里就不出那一项(要的参数——原话、这一轮的那句——都已经绑进去了)
    var refill: (@MainActor () -> Void)?
    var answerAgain: (@MainActor () -> Void)?
    var speak: (@MainActor () -> Void)?
    var showRecord: (@MainActor () -> Void)?
    var fork: (@MainActor () -> Void)?

    /// 「⋯」出不出现:除了复制还有别的动作
    var hasMore: Bool { refill != nil || answerAgain != nil || speak != nil || showRecord != nil || fork != nil }

    /// 这一行的动作给不给:人说的话(打了字的)与写完的回复给;正在写的回复(没时刻)、
    /// 只带附件没打字的话、工具行、任务卡、提示行不给。`ask` 是这一轮人说的那句(事件开的轮为 nil,
    /// 「再答一遍」就不出);`services` 是接了的几路处理,不给就只有复制
    static func forRow(_ message: ChatFeed.Message, isPinned: Bool, ask: String? = nil,
                       services: ChatMessageActions? = nil) -> MessageActions? {
        switch message.kind {
        case .assistant:
            guard message.time != nil else { return nil }
            var actions = MessageActions(pinned: isPinned)
            // 把这一轮的原话绑进去;没有原话就不出这一项
            actions.answerAgain = ask.flatMap { text in services?.answerAgain.map { handle in { @MainActor in handle(text) } } }
            actions.speak = services?.speak.map { handle in { @MainActor in handle(Self.speech(of: message.kind)) } }
            actions.showRecord = services?.showRecord
            // 「从这里另开一条对话」只给跑完的一轮(带着合计、找得到事件序号的)最后那条回复
            if message.turn != nil {
                actions.fork = message.seq.flatMap { seq in services?.fork.map { handle in { @MainActor in handle(seq) } } }
            }
            return actions
        case .user(let text, _):
            guard !text.isEmpty else { return nil }
            var actions = MessageActions(pinned: isPinned)
            actions.refill = services?.refill.map { handle in { @MainActor in handle(text) } }
            actions.showRecord = services?.showRecord
            return actions
        case .tool, .task, .notice, .eventLabel:
            return nil
        }
    }

    /// 朗读念的那一句:回复去掉 Markdown 标记;别的行念不出,是空串(接了也只会闭嘴)
    private static func speech(of kind: ChatFeed.Kind) -> String {
        guard case .assistant(let markdown) = kind else { return "" }
        return SpeechText.plain(markdown)
    }

    /// 列表里最后一条写完的话:它的动作常显。正在写的那条(草稿,没时刻)不算,来源标签行(定时、Webhook 那一行,
    /// 有时刻但没有动作)也不算——落到它身上,真正最后一条消息的按钮就常显不出来
    static func pinnedID(in messages: [ChatFeed.Message], draftID: Int?) -> Int? {
        messages.last(where: { $0.time != nil && $0.id != draftID && forRow($0, isPinned: false) != nil })?.id
    }
}

/// 念出来的那一句(ADR-0059 第三批「朗读这条」):回复的 Markdown 去掉标记——代码块整段不念,行内代码与链接只留文字,
/// 强调符号、标题的井号、引用的尖括号、表格的竖线都去掉;换行念成句号(与收尾时念的那一句同一个办法)
enum SpeechText {
    static func plain(_ markdown: String) -> String {
        // 次序有讲究:先整段的,再行内的
        let rules: [(pattern: String, template: String)] = [
            ("(?s)```.*?```", ""), // 代码块整段不念
            ("`([^`]*)`", "$1"), // 行内代码只留内容
            ("!?\\[([^]]*)\\]\\([^)]*\\)", "$1"), // 链接、图:只留文字(图的替代文字)
            ("[*_~#>|]+", ""), // 强调、标题的井号、引用、表格的竖线
            ("(?m)^\\s*-{3,}\\s*$", ""), // 分隔线
        ]
        var text = markdown
        for rule in rules { text = replacing(rule.pattern, with: rule.template, in: text) }
        return text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "。")
    }

    private static func replacing(_ pattern: String, with template: String, in text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        return regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }
}

/// 复制时往剪贴板放什么(ADR-0059 第一批):回复是 Markdown 原文加富文本两种口味;
/// 用户的话只有原话纯文本;别的行没有
@MainActor
enum MessageCopy {
    struct Payload {
        let plain: String
        let rich: NSAttributedString?
    }

    static func payload(for kind: ChatFeed.Kind) -> Payload? {
        switch kind {
        case .assistant(let markdown):
            Payload(plain: markdown, rich: attributed(from: markdown))
        case .user(let text, _):
            Payload(plain: text, rich: nil)
        case .tool, .task, .notice, .eventLabel:
            nil
        }
    }

    // MARK: - Markdown 转富文本

    /// 富文本口味由 cmark 的语法树转(swift-markdown-ui 屏上用的同一个解析器,不用再引一个;
    /// 不走网页引擎):标题、强调、行内代码、代码块、列表、引用、链接,表格按制表符分列。
    /// 颜色不烤进文本里:贴到深色的备忘录里还是随外观的字色,只带字形(粗、斜、等宽、大小)。
    /// 转不出来的(理论上不会)回 nil,剪贴板就只放纯文本。
    static func attributed(from markdown: String) -> NSAttributedString? {
        let text = NSMutableAttributedString()
        MarkdownTree.read(markdown) { document in
            for block in document.children { write(block, into: text) }
        }
        // 末尾的换行是段落分隔用的,贴出去不带
        while text.string.hasSuffix("\n") {
            text.deleteCharacters(in: NSRange(location: text.length - 1, length: 1))
        }
        return text.length > 0 ? text : nil
    }

    /// 代码块的复制只有代码本身(不带 ```),富文本口味给等宽字
    static func codeSnippet(_ code: String) -> NSAttributedString {
        NSAttributedString(string: code, attributes: [.font: Fonting.mono()])
    }

    /// 富文本里用得到的字:大小只从令牌取(标题按屏上主题的同一份倍数,`ChatStyle.headingScale`),不写死
    private enum Fonting {
        static func body() -> NSFont { NSFont.systemFont(ofSize: DesignTokens.Typography.bodySize) }
        static func heading(_ level: Int) -> NSFont {
            NSFont.systemFont(ofSize: DesignTokens.Typography.bodySize * ChatStyle.headingScale(level), weight: .semibold)
        }

        static func mono() -> NSFont { NSFont.monospacedSystemFont(ofSize: DesignTokens.Typography.monoSize, weight: .regular) }
        static func bold(_ font: NSFont) -> NSFont { NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
        static func italic(_ font: NSFont) -> NSFont { NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
    }

    /// 把一个块写进富文本。`prefix` 是引用的竖线;列表的符号在 `listMark` 里,只给项的第一行,
    /// 项里折行的接两格缩进
    private static func write(_ block: Node, into text: NSMutableAttributedString, linePrefix: String = "", listMark: String? = nil) {
        switch block.type {
        case "paragraph":
            let start = text.length
            for inline in block.children { write(inline, into: text, font: Fonting.body()) }
            prefixLines(text, from: start, prefix: linePrefix, firstLineMark: listMark)
            append("\n", to: text, attributes: [:])
        case "heading":
            let heading = Fonting.heading(block.headingLevel)
            let start = text.length
            for inline in block.children { write(inline, into: text, font: heading) }
            prefixLines(text, from: start, prefix: linePrefix, firstLineMark: listMark)
            append("\n", to: text, attributes: [:])
        case "code_block":
            let start = text.length
            append(block.literal ?? "", to: text, attributes: [.font: Fonting.mono()])
            if !text.string.hasSuffix("\n") { append("\n", to: text, attributes: [:]) }
            prefixLines(text, from: start, prefix: linePrefix, firstLineMark: listMark)
        case "block_quote":
            let inner = NSMutableAttributedString()
            for (position, child) in block.children.enumerated() { write(child, into: inner, listMark: position == 0 ? listMark : nil) }
            let start = text.length
            text.append(inner)
            prefixLines(text, from: start, prefix: "│ \(linePrefix)", firstLineMark: nil)
        case "list":
            let ordered = block.listType == CMARK_ORDERED_LIST
            let tight = block.listTight
            for (index, item) in block.children.enumerated() {
                let mark = item.type == "tasklist"
                    ? (item.taskChecked ? "[x] " : "[ ] ")
                    : (ordered ? "\(block.listStart + index). " : "• ")
                // 符号只写在项的第一块上:一项里有好几块(两个段落、段落加代码块)时,后面的块不再重复
                for (position, child) in item.children.enumerated() {
                    write(child, into: text, linePrefix: linePrefix, listMark: position == 0 ? mark : nil)
                }
                // 松排的列表项之间空一行;紧排的靠段落自己的换行分项
                if index < block.children.count - 1, !tight { append("\n", to: text, attributes: [:]) }
            }
        case "table":
            for row in block.children {
                let isHeader = row.type == "table_header"
                let font = isHeader ? Fonting.bold(Fonting.body()) : Fonting.body()
                let start = text.length
                for (index, cell) in row.children.enumerated() {
                    if index > 0 { append("\t", to: text, attributes: [:]) }
                    for inline in cell.children { write(inline, into: text, font: font) }
                }
                prefixLines(text, from: start, prefix: linePrefix, firstLineMark: nil)
                append("\n", to: text, attributes: [:])
            }
        case "thematic_break":
            let start = text.length
            append("─────", to: text, attributes: [.font: Fonting.body()])
            prefixLines(text, from: start, prefix: linePrefix, firstLineMark: nil)
            append("\n", to: text, attributes: [:])
        default:
            break // HTML 块不进剪贴板:贴出去是一段标签原文,没有意义
        }
    }

    /// 段尾接一段带属性的字符串(NSAttributedString 没有直接带属性的 append,借 mutableString 再补属性)
    private static func append(_ string: String, to text: NSMutableAttributedString, attributes: [NSAttributedString.Key: Any]) {
        let start = text.length
        text.mutableString.append(string)
        text.addAttributes(attributes, range: NSRange(location: start, length: (string as NSString).length))
    }

    /// 行内的一小段。`link` 是外层链接的地址(链接里可以有强调、代码)
    private static func write(_ inline: Node, into text: NSMutableAttributedString, font: NSFont, link: URL? = nil) {
        switch inline.type {
        case "text":
            append(inline.literal ?? "", to: text, attributes: link.map { [.font: font, .link: $0] } ?? [.font: font])
        case "softbreak":
            append(" ", to: text, attributes: [.font: font])
        case "linebreak":
            append("\n", to: text, attributes: [.font: font])
        case "code":
            append(inline.literal ?? "", to: text, attributes: [.font: Fonting.mono()])
        case "emph":
            let emphasized = Fonting.italic(font)
            for child in inline.children { write(child, into: text, font: emphasized, link: link) }
        case "strong":
            let strengthened = Fonting.bold(font)
            for child in inline.children { write(child, into: text, font: strengthened, link: link) }
        case "strikethrough":
            let start = text.length
            for child in inline.children { write(child, into: text, font: font, link: link) }
            text.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue,
                              range: NSRange(location: start, length: text.length - start))
        case "link":
            let destination = URL(string: inline.url ?? "") ?? link
            for child in inline.children { write(child, into: text, font: font, link: destination) }
        case "image":
            // 不取图,复制的是替代文字
            for child in inline.children { write(child, into: text, font: font, link: link) }
        default:
            break // 行内 HTML 不进剪贴板
        }
    }

    /// 从 `from` 起,给这个块的每一行行首接上前缀:首行用 `firstLineMark`(列表的符号),其余行用
    /// `prefix`(引用的「│」,嵌在列表里时跟着缩进)。行首位置先量好再从后往前插,插入不会让
    /// 还没插到的位置错位
    private static func prefixLines(_ text: NSMutableAttributedString, from: Int, prefix: String, firstLineMark: String?) {
        let plain = text.string as NSString
        guard !prefix.isEmpty || firstLineMark != nil else { return }
        var starts: [Int] = [from]
        var location = from
        while location < plain.length {
            let line = plain.lineRange(for: NSRange(location: location, length: 0))
            if line.lowerBound > from, line.lowerBound < plain.length { starts.append(line.lowerBound) }
            if line.length == 0 || line.upperBound >= plain.length { break }
            location = line.upperBound
        }
        for index in starts.indices.reversed() {
            let mark = index == 0 ? (firstLineMark ?? prefix) : prefix
            if !mark.isEmpty {
                text.insert(NSAttributedString(string: mark, attributes: [.font: Fonting.body()]), at: starts[index])
            }
        }
    }
}

/// 解析一段 markdown。这里是全 Vela 唯一 import cmark 的文件,屏上的行内代码与链接(`ReplyPieces`)也从这里读
enum MarkdownTree {
    /// 树只在 `read` 里有效,出来就放掉
    @discardableResult
    static func read<Result>(_ markdown: String, _ read: (Node) -> Result) -> Result? {
        cmark_gfm_core_extensions_ensure_registered()
        guard let parser = cmark_parser_new(CMARK_OPT_DEFAULT) else { return nil }
        defer { cmark_parser_free(parser) }
        // 与 swift-markdown-ui 的 MarkdownParser 同一份扩展清单,解析出的树才与屏上的一致
        for name in ["autolink", "strikethrough", "tagfilter", "tasklist", "table"] {
            if let syntaxExtension = cmark_find_syntax_extension(name) {
                cmark_parser_attach_syntax_extension(parser, syntaxExtension)
            }
        }
        cmark_parser_feed(parser, markdown, markdown.utf8.count)
        guard let document = cmark_parser_finish(parser) else { return nil }
        defer { cmark_node_free(document) }
        return read(Node(document))
    }
}

/// cmark 节点的 Swift 小包装:只认类型字符串与子节点、字面量这几样(类型字符串与 swift-markdown-ui
/// 的 MarkdownParser 同一套)
struct Node {
    let pointer: UnsafeMutablePointer<cmark_node>

    /// 类型字符串:"paragraph"、"heading"、"table"、"table_header"、"strikethrough" 这些
    var type: String { String(cString: cmark_node_get_type_string(pointer)) }
    var children: [Node] { Array(NodeSequence(pointer)) }
    var literal: String? { cmark_node_get_literal(pointer).map { String(cString: $0) } }
    var url: String? { cmark_node_get_url(pointer).map { String(cString: $0) } }
    var headingLevel: Int { Int(cmark_node_get_heading_level(pointer)) }
    var listType: cmark_list_type { cmark_node_get_list_type(pointer) }
    var listStart: Int { Int(cmark_node_get_list_start(pointer)) }
    var listTight: Bool { cmark_node_get_list_tight(pointer) != 0 }
    var taskChecked: Bool { cmark_gfm_extensions_get_tasklist_item_checked(pointer) }

    init(_ pointer: UnsafeMutablePointer<cmark_node>) { self.pointer = pointer }
}

/// 一层一层走 cmark 的树
struct NodeSequence: Sequence, IteratorProtocol {
    private var current: UnsafeMutablePointer<cmark_node>?

    init(_ start: UnsafeMutablePointer<cmark_node>) { current = cmark_node_first_child(start) }

    mutating func next() -> Node? {
        guard let node = current else { return nil }
        current = cmark_node_next(node)
        return Node(node)
    }
}

// MARK: - 复制按钮

/// 挤在小字行里的图标多大:与旁边 10pt 的时间、用量一般高,字重降一级,不比字抢眼(DESIGN.md「图标按钮」)
private enum InlineIcon {
    static let font = DesignTokens.Typography.iconXs.weight(.medium)
}

/// 行内规格的复制按钮(DESIGN.md「图标按钮」挤在文字行里的一档、「控件的状态」):20×20 点击区、
/// `icon-xs` 图标(见 `InlineIcon`)、说明文字的灰,悬停才出一层圆底、按下整颗变淡(`CapsuleButtonStyle`)。
/// 点了图标换对勾,约 1 秒后换回;读屏念「已复制」。
struct CopyActionButton: View {
    var title = "复制"
    /// 自带的一层底:叠在代码块上时用,底下的代码不透出来(填充的一档加一圈细边,两种外观都看得清)
    var backing: Color?
    /// 复制要做的写剪贴板那一步;念「已复制」与图标换对勾由按钮自己交代
    let write: () -> Void

    @State private var copyCount = 0
    @State private var showCheckmark = false

    var body: some View {
        Button {
            write()
            copyCount += 1
            ScreenReader.announce("已复制", priority: .medium)
        } label: {
            Image(systemName: showCheckmark ? "checkmark" : "doc.on.doc")
                .font(InlineIcon.font)
                .imageScale(.small) // 两张纸叠着的图形天生偏高,收到与旁边的汉字一样高
                .foregroundStyle(SurfaceColors.secondaryText)
                .frame(width: ActivityMetrics.minHitHeight, height: ActivityMetrics.minHitHeight)
                .background {
                    if let backing {
                        Circle()
                            .fill(backing)
                            .overlay(Circle().strokeBorder(SurfaceColors.edge, lineWidth: 1))
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(CapsuleButtonStyle())
        // 不进键盘焦点:系统开着「全键盘操作」时按钮是可聚焦的,窗口一建出来它就可能拿到焦点、画出一圈焦点环,
        // 还会把键盘焦点从输入框手里抢走。第一批「键盘聚焦到它才亮」这一路没做(ADR-0059 实施记录),
        // 只用键盘或读屏的人走右键菜单;读屏照样挪得到、按得下,不经键盘焦点
        .focusable(false)
        .help(title)
        .accessibilityLabel(title)
        .task(id: copyCount) {
            guard copyCount > 0 else { return }
            showCheckmark = true
            try? await Task.sleep(for: .seconds(1)) // 约 1 秒后换回;到点必换,不悬着
            showCheckmark = false
        }
    }
}

/// 代码块右上角的复制:同一枚按钮,自带一层底。停到代码块上才出(`ReplyCodeBlock` 接线)
struct CodeBlockCopyButton: View {
    /// 代码原文(不带 ```)
    let code: String

    var body: some View {
        CopyActionButton(title: "复制代码", backing: SurfaceColors.fillActive) {
            MessageClipboard.write(code, MessageCopy.codeSnippet(code))
        }
    }
}

/// 「⋯」(ADR-0059 第三批):行内规格的图标按钮,与复制按钮同一套规格,点了出这一条消息的菜单(系统的)。
/// `items` 是菜单里的项:右键菜单里去掉复制的那几样;不进键盘焦点(理由同复制按钮)
struct MessageMoreMenu<Items: View>: View {
    @ViewBuilder let items: Items

    var body: some View {
        Menu {
            items
        } label: {
            Image(systemName: "ellipsis")
                .font(InlineIcon.font)
                .foregroundStyle(SurfaceColors.secondaryText)
                .frame(width: ActivityMetrics.minHitHeight, height: ActivityMetrics.minHitHeight)
                .contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(CapsuleButtonStyle())
        .menuIndicator(.hidden)
        .focusable(false)
        .help("更多操作")
        .accessibilityLabel("更多操作")
    }
}
