import Foundation
import MarkdownUI
import StatusSurface
import SwiftUI

/// 代码块的上色:注释、字符串、数字、关键字、类型名几样,按语言分几类认,不做完整的语法分析。
/// 自己写而不引高亮库:回复每秒重排二十次,要当场上得了色,现成的库都要跑一个 JavaScript 引擎。
/// 没写语言的、认不出的不上色;不论上不上色,字一个不改
struct ReplyCodeHighlighter: CodeSyntaxHighlighter {
    /// 再长的不上色,免得拖慢
    private static let limit = 20000

    func highlightCode(_ code: String, language: String?) -> Text { Text(Self.colored(code, language: language)) }

    static func colored(_ code: String, language: String?) -> AttributedString {
        guard code.utf16.count <= limit, let name = language?.split(whereSeparator: { " {:,".contains($0) }).first?.lowercased() else {
            return AttributedString(code)
        }
        if name == "diff" || name == "patch" { return diff(code) }
        guard let grammar = Grammar.of(name) else { return AttributedString(code) }

        let source = code as NSString
        var result = AttributedString()
        var end = 0
        for match in grammar.regex.matches(in: code, range: NSRange(location: 0, length: source.length)) {
            guard let color = grammar.color(of: match, in: source) else { continue }
            result += AttributedString(source.substring(with: NSRange(location: end, length: match.range.location - end)))
            result += AttributedString(source.substring(with: match.range), attributes: AttributeContainer().foregroundColor(color))
            end = match.range.upperBound
        }
        return result + AttributedString(source.substring(from: end))
    }

    /// 改动对照:加的行绿,删的行红
    private static func diff(_ code: String) -> AttributedString {
        code.split(separator: "\n", omittingEmptySubsequences: false).enumerated().reduce(into: AttributedString()) { result, line in
            var text = AttributedString((line.offset == 0 ? "" : "\n") + line.element)
            if line.element.hasPrefix("+") { text.foregroundColor = SurfaceColors.Ink.green }
            if line.element.hasPrefix("-") { text.foregroundColor = SurfaceColors.Ink.red }
            if line.element.hasPrefix("@@") { text.foregroundColor = SurfaceColors.Ink.blue }
            result += text
        }
    }
}

/// 一类语言怎么认。四个分组依次是注释、字符串、数字、词;字符串与注释没收尾的(还在写)一直算到末尾或行末
private struct Grammar {
    let regex: NSRegularExpression
    let keywords: Set<String>
    var ignoresCase = false
    /// 大写开头的词当类型名
    var marksTypes = true
    /// 后面跟着冒号的是键
    var marksKeys = false

    func color(of match: NSTextCheckingResult, in source: NSString) -> Color? {
        if match.range(at: 1).length > 0 { return SurfaceColors.secondaryText }
        if marksKeys, isKey(match.range, in: source) { return SurfaceColors.Ink.blue }
        if match.range(at: 2).length > 0 { return SurfaceColors.Ink.green }
        if match.range(at: 3).length > 0 { return SurfaceColors.Ink.orange }
        let word = source.substring(with: match.range)
        // 没有关键字的是标记语言:认出来的词都是标签名
        if keywords.isEmpty || keywords.contains(ignoresCase ? word.lowercased() : word) { return SurfaceColors.Ink.red }
        return marksTypes && word.first?.isUppercase == true ? SurfaceColors.Ink.blue : nil
    }

    private func isKey(_ range: NSRange, in source: NSString) -> Bool {
        range.upperBound < source.length && source.character(at: range.upperBound) == UInt16(UnicodeScalar(":").value)
    }

    private init?(comment: String, word: String = #"[@#]?\b[A-Za-z_]\w*"#, keywords: String, ignoresCase: Bool = false,
                  marksTypes: Bool = true, marksKeys: Bool = false) {
        let string = #""""[\s\S]*?(?:"""|\z)|"(?:\\.|[^"\\\n])*+"?|'(?:\\.|[^'\\\n])*+'?|`(?:\\.|[^`\\])*+`?"#
        guard let regex = try? NSRegularExpression(pattern: "(\(comment))|(\(string))|(\\b\\d[\\w.]*)|(\(word))") else { return nil }
        self.regex = regex
        self.keywords = Set(keywords.split(separator: " ").map(String.init))
        self.ignoresCase = ignoresCase
        self.marksTypes = marksTypes
        self.marksKeys = marksKeys
    }

    static func of(_ language: String) -> Grammar? {
        switch language {
        case "swift", "kotlin", "kt", "java", "scala", "groovy", "gradle", "js", "javascript", "jsx", "ts", "typescript", "tsx", "go", "rust", "rs",
             "c", "h", "cpp", "c++", "cc", "objc", "objective-c", "cs", "csharp", "c#", "php", "dart", "proto", "protobuf", "zig":
            braces
        case "css", "scss", "less": styles
        case "json", "jsonc", "json5", "yaml", "yml", "toml", "ini", "properties", "conf": data
        case "python", "py", "ruby", "rb", "elixir", "r", "perl": scripts
        case "sh", "bash", "zsh", "shell", "console", "fish", "dockerfile", "docker", "makefile", "make", "powershell", "ps1": shell
        case "sql", "mysql", "postgresql", "sqlite", "lua": dashes
        case "html", "xml", "svg", "vue", "svelte", "plist": markup
        default: nil
        }
    }

    private static let slashes = #"//[^\n]*|/\*[\s\S]*?(?:\*/|\z)"#
    private static let hash = #"(?<!\S)#[^\n]*"#

    private static let braces = Grammar(comment: slashes, keywords: """
    abstract actor any as associatedtype async auto await boolean bool break byte case catch chan char class companion const constexpr continue data \
    default defer delete do double dyn echo else enum export extends extension extern false fileprivate final finally float fn for foreach from fun func \
    function go goto guard if impl implements import in indirect init inline inout instanceof int interface internal is isolated lateinit let long loop \
    map match message mod module mut mutating namespace new nil nonisolated null nullptr object open operator optional override package private protected \
    protocol pub public range readonly ref repeat required rethrows return sealed select self Self short signed sizeof some static string struct super \
    suspend switch synchronized template this throw throws trait true try type typealias typedef typeof undefined union unowned unsafe unsigned use using \
    val var virtual void volatile weak when where while yield @State @MainActor @Observable @Test #expect #if #else #endif #include #define
    """)
    private static let styles = Grammar(comment: slashes, word: #"[@]?[A-Za-z_-][\w-]*"#, keywords: "@media @import @keyframes @supports !important",
                                        marksTypes: false, marksKeys: true)
    private static let data = Grammar(comment: "\(hash)|(?<!:)//[^\\n]*", word: #"[A-Za-z_][\w.-]*"#, keywords: "true false null yes no on off",
                                      marksTypes: false, marksKeys: true)
    private static let scripts = Grammar(comment: hash, keywords: """
    and as assert async await begin break case class continue def defmodule del do elif else elsif end ensure except False finally for from function global \
    if import in is lambda library match module next nil None nonlocal not or pass raise redo require rescue return self super then True true false try \
    unless until when while with yield
    """)
    private static let shell = Grammar(comment: hash, word: #"[A-Za-z_][\w-]*"#, keywords: """
    if then else elif fi for in do done while until case esac function return local export set unset source exit break continue sudo cd echo \
    FROM RUN CMD COPY ADD ENV ARG WORKDIR EXPOSE ENTRYPOINT USER VOLUME
    """, marksTypes: false)
    private static let dashes = Grammar(comment: #"--[^\n]*|/\*[\s\S]*?(?:\*/|\z)"#, keywords: """
    add all alter and as asc begin between by case column commit create cross default delete desc distinct do drop else elseif end exists false for foreign \
    from full function group having if in index inner insert into is join key left like limit local nil not null offset on or order outer primary references \
    repeat returning return right rollback select set table then transaction true union unique until update using values view when where while with
    """, ignoresCase: true, marksTypes: false)
    private static let markup = Grammar(comment: #"<!--[\s\S]*?(?:-->|\z)"#, word: #"(?:(?<=<)|(?<=</))[A-Za-z][\w:-]*"#, keywords: "", marksTypes: false)
}
