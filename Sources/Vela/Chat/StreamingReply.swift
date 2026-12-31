import MarkdownUI
import Observation
import StatusSurface
import SwiftUI

/// 正在写的回复:边写边按 Markdown 排。模型一阵一阵地给字,这里按固定的拍子匀着放出来——
/// 看着是连着写的,也把重排压到一秒二十次以内(每来一个字就重排一遍,长回复会拖住整个窗口)
struct StreamingReply: View {
    let text: String
    @State private var pace: ReplyPace

    init(text: String) {
        self.text = text
        _pace = State(initialValue: ReplyPace(text)) // 一出现就有的字直接出,之后长出来的才匀着放
    }

    var body: some View {
        ReplyMarkdown(text: MarkdownTail.mended(pace.shown))
            .onChange(of: text) { _, new in pace.catchUp(to: new) }
            .onDisappear { pace.stop() }
    }
}

/// 放字的拍子
@MainActor
@Observable
final class ReplyPace {
    private static let beat: Duration = .milliseconds(50)

    private(set) var shown: String
    @ObservationIgnored private var target: String
    @ObservationIgnored private var task: Task<Void, Never>?

    init(_ text: String) {
        shown = text
        target = text
    }

    func catchUp(to text: String) {
        target = text
        guard text.hasPrefix(shown) else { // 换了一段,不是接着写
            shown = text
            return
        }
        guard task == nil else { return }
        // 放完就停,下一批字来了再起
        task = Task { [weak self] in
            while !Task.isCancelled, let self, self.step() { try? await Task.sleep(for: Self.beat) }
            self?.task = nil
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    /// 放一拍;还有没放完的交回真。积得多就放得快,落后不超过几拍
    private func step() -> Bool {
        guard target.hasPrefix(shown) else { shown = target; return false }
        let rest = target.dropFirst(shown.count)
        guard !rest.isEmpty else { return false }
        shown += rest.prefix(max(2, rest.count / 4))
        return true
    }
}

/// 写到一半的 Markdown,末尾那点还没写完的标记先替它补上或藏起来:不然「**重点」会先露出星号,
/// 写完再一跳变成粗体。只动最后一行;没写完的代码块解析器自己认得,不用补
enum MarkdownTail {
    static func mended(_ text: String) -> String {
        let start = text.lastIndex(of: "\n").map(text.index(after:)) ?? text.startIndex
        let head = text[..<start], line = text[start...]
        let bare = line.trimmingCharacters(in: .whitespaces)
        if insideCodeBlock(head) {
            // 代码块的收尾只写出来一两个反引号
            return !bare.isEmpty && bare.allSatisfy { $0 == "`" } ? String(head) : text
        }
        // 只有标记、还没有字:「-」会把上一行变成标题,「##」「1.」会先露出来
        if bare.isEmpty || bare.hasPrefix("|") { return tableTail(head) }
        if bare.allSatisfy({ "-=*_#>+~`".contains($0) }) || bare.wholeMatch(of: /\d+[.)]/) != nil { return String(head) }
        return head + inline(line)
    }

    private static func insideCodeBlock(_ text: Substring) -> Bool {
        var fence: Character?
        for line in text.split(separator: "\n") {
            let line = line.drop { $0 == " " }
            guard let mark = line.first, mark == "`" || mark == "~", line.prefix(while: { $0 == mark }).count >= 3 else { continue }
            if fence == nil { fence = mark } else if fence == mark { fence = nil }
        }
        return fence != nil
    }

    /// 表格:分隔行写完之前认不出是表格,先不出;之后没写完的那一行也不出,一行一行地长
    private static func tableTail(_ head: Substring) -> String {
        var rows = head.split(separator: "\n", omittingEmptySubsequences: false).dropLast()
        let table = rows.reversed().prefix { $0.drop { $0 == " " }.hasPrefix("|") }.count
        guard table == 1 else { return String(head) }
        rows.removeLast() // 只有表头
        return rows.map { $0 + "\n" }.joined()
    }

    /// 行内:没配上对的强调与代码补上另一半,没写完的链接只留文字
    private static func inline(_ line: Substring) -> String {
        let chars = Array(line)
        var out = "", open: [String] = [], index = 0
        while index < chars.count {
            let char = chars[index]
            if char == "\\" {
                guard index + 1 < chars.count else { break }
                out += String(chars[index...index + 1])
                index += 2
            } else if char == "`" {
                let run = length(of: char, in: chars, at: index)
                let body = index + run
                guard let end = closing(run, in: chars, from: body) else {
                    if body < chars.count { out += String(chars[index...]) + String(repeating: "`", count: run) }
                    break
                }
                out += String(chars[index..<end])
                index = end
            } else if char == "*" || char == "~" {
                let run = length(of: char, in: chars, at: index), mark = String(repeating: char, count: run)
                let next = index + run < chars.count ? chars[index + run] : nil
                if let last = open.last, last.first == char {
                    // 收尾的标记只写出来一半:先不出,下面会补全
                    if run >= last.count { out += mark; open.removeLast() } else if next != nil { out += mark }
                } else if let next, !next.isWhitespace {
                    out += mark
                    if char == "*" || run == 2 { open.append(mark) }
                } else if next != nil {
                    out += mark // 列表的「* 」、两边都空着的星号
                }
                index += run
            } else if char == "[" || char == "!" && index + 1 < chars.count && chars[index + 1] == "[" {
                let label = index + (char == "!" ? 2 : 1)
                switch link(chars, label: label) {
                case .whole(let end):
                    out += String(chars[index..<end])
                    index = end
                case .plain:
                    out.append(char)
                    index += 1
                case .partial(let textEnd):
                    if char == "[" { out += inline(String(chars[label..<textEnd])[...]) }
                    index = chars.count
                }
            } else {
                out.append(char)
                index += 1
            }
        }
        guard !open.isEmpty else { return out }
        // 收尾的标记前面不能是空白,不然不算收尾
        while out.last?.isWhitespace == true { out.removeLast() }
        return out + open.reversed().joined()
    }

    private enum Link {
        /// 写完了,到这里为止
        case whole(end: Int)
        /// 方括号后面没跟着地址:不是链接
        case plain
        /// 没写完;文字到这里为止
        case partial(textEnd: Int)
    }

    private static func link(_ chars: [Character], label: Int) -> Link {
        guard let close = chars[label...].firstIndex(of: "]") else { return .partial(textEnd: chars.count) }
        guard close + 1 < chars.count else { return .partial(textEnd: close) }
        guard chars[close + 1] == "(" else { return .plain }
        guard let end = chars[(close + 2)...].firstIndex(of: ")") else { return .partial(textEnd: close) }
        return .whole(end: end + 1)
    }

    private static func length(of char: Character, in chars: [Character], at index: Int) -> Int {
        chars[index...].prefix { $0 == char }.count
    }

    /// 同样长的一串反引号在哪儿收尾
    private static func closing(_ run: Int, in chars: [Character], from start: Int) -> Int? {
        var index = start
        while index < chars.count {
            guard chars[index] == "`" else { index += 1; continue }
            let count = length(of: "`", in: chars, at: index)
            index += count
            if count == run { return index }
        }
        return nil
    }
}
