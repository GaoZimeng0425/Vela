import Foundation
import SwiftParser
import SwiftSyntax
import Testing

/// 扫 `Sources/`:每个滚动区都渐隐自己的边缘(DESIGN.md「滚动区的边缘」)。
/// - SwiftUI 的 `ScrollView`:修饰链上要有 `.scrollFade`
/// - 自己建的 AppKit 滚动视图:同一个文件里要接上 `ClipViewFade`
/// 不套的写进例外清单,带上理由
struct ScrollFadeScanTests {
    /// 哪个文件、几处、为什么不套
    private static let exemptions: [String: (count: Int, why: String)] = [
        "Sources/Vela/Chat/ChatView.swift": (1, "消息列表:顶上是条底下的过渡(BarFade),底下垫在输入卡片的玻璃后面"),
        "Sources/Vela/Settings/PreviewSettingsPage.swift": (1, "设置窗口的一页:下边在 SettingsWindow 里和各页一起套,顶上是 BarFade"),
    ]

    private final class Scanner: SyntaxVisitor {
        var bare: [Int] = []
        private let converter: SourceLocationConverter

        init(tree: SourceFileSyntax) {
            converter = SourceLocationConverter(fileName: "", tree: tree)
            super.init(viewMode: .sourceAccurate)
        }

        override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
            let callee = node.calledExpression.trimmedDescription
            let isScrollView = callee == "ScrollView" || callee == "SwiftUI.ScrollView"
            let isAppKit = callee == "NSScrollView" || callee == "NSTextView.scrollableTextView"
            if isScrollView && !Self.modifiers(on: node).contains("scrollFade") || isAppKit {
                bare.append(converter.location(for: node.positionAfterSkippingLeadingTrivia).line)
            }
            return .visitChildren
        }

        /// `x.a().b()` 里套在 `x` 外面的修饰符名
        private static func modifiers(on node: FunctionCallExprSyntax) -> [String] {
            var names: [String] = []
            var current = Syntax(node)
            while let member = current.parent?.as(MemberAccessExprSyntax.self), member.base?.id == current.id,
                  let call = member.parent?.as(FunctionCallExprSyntax.self) {
                names.append(member.declName.baseName.text)
                current = Syntax(call)
            }
            return names
        }
    }

    /// 这份源码里没套渐隐的滚动区在第几行
    private static func bare(in source: String) -> [Int] {
        let tree = Parser.parse(source: source)
        let scanner = Scanner(tree: tree)
        scanner.walk(tree)
        // AppKit 那种不挂修饰符:文件里接了 ClipViewFade 就算套上了
        guard source.contains("ClipViewFade(") else { return scanner.bare }
        let lines = source.components(separatedBy: "\n")
        return scanner.bare.filter { !lines[$0 - 1].contains("scrollableTextView") && !lines[$0 - 1].contains("NSScrollView(") }
    }

    @Test("扫描认得没套的滚动区,套了的放过", .timeLimit(.minutes(1)))
    func scannerWorks() {
        #expect(Self.bare(in: "let a = ScrollView { x }\nlet b = ScrollView(.horizontal) { x }.scrollFade(.horizontal)") == [1])
        #expect(Self.bare(in: "let a = ScrollView {\n x\n }\n .padding()\n .scrollFade()") == [])
        #expect(Self.bare(in: "let a = VStack { ScrollView { x } }.scrollFade()") == [1])
        #expect(Self.bare(in: "let a = NSTextView.scrollableTextView()") == [1])
        #expect(Self.bare(in: "let a = NSTextView.scrollableTextView()\nlet b = ClipViewFade(a)") == [])
    }

    @Test("Sources 里每个滚动区要么渐隐边缘,要么在例外清单里", .timeLimit(.minutes(5)))
    func everyScrollViewFades() throws {
        let root = URL(fileURLWithPath: #filePath) // Tests/VelaTests/本文件 → 仓库根;feat-test 读:Sources/
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let enumerator = FileManager.default.enumerator(at: root.appendingPathComponent("Sources"), includingPropertiesForKeys: nil)
        var found: [String: [Int]] = [:]
        var scanned = 0
        while let file = enumerator?.nextObject() as? URL {
            guard file.pathExtension == "swift" else { continue }
            scanned += 1
            let source = try String(contentsOf: file, encoding: .utf8)
            guard source.contains("ScrollView") || source.contains("scrollableTextView") else { continue }
            let lines = Self.bare(in: source)
            if !lines.isEmpty { found[file.path.replacingOccurrences(of: root.path + "/", with: "")] = lines }
        }
        #expect(scanned > 0, "一个源码文件都没扫到,路径算错了")
        let stray = found.filter { $0.value.count != Self.exemptions[$0.key]?.count }
        #expect(stray.isEmpty, "这些滚动区没有渐隐边缘:加 .scrollFade,或写进例外清单:\(stray)")
        // 例外用不上了就删掉
        let unused = Self.exemptions.keys.filter { found[$0] == nil }
        #expect(unused.isEmpty, "\(unused)")
    }
}
