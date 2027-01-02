import Foundation
import SwiftParser
import SwiftSyntax
import Testing

/// 扫 `Sources/`:每个滚动区都渐隐自己的边缘(DESIGN.md「滚动区的边缘」)。
/// - SwiftUI 的 `ScrollView`、`Form`、`List`、`TextEditor`、`Table`:修饰链上要有 `.scrollFade`
/// - 自己建的 AppKit 滚动视图(`NSScrollView`、各种 `scrollable…TextView` 工厂,子类调用的也算):
///   同一个文件里接 `ClipViewFade` 的次数不少于建的个数
/// 不套的按「哪个文件、哪一种、几处」写进例外清单,带上理由
struct ScrollFadeScanTests {
    private static let containers = ["ScrollView", "Form", "List", "TextEditor", "Table"]

    private struct Exemption {
        let file: String
        let kind: String
        var count = 1
        let why: String
    }

    private static let settingsWindow = "Sources/Vela/Settings/SettingsWindow.swift"
    private static let inSettingsWindow = "设置窗口的一页:下边在 SettingsWindow 里和各页一起套,顶上是 BarFade"

    private static let exemptions: [Exemption] = [
        Exemption(file: "Sources/Vela/Chat/ChatView.swift", kind: "ScrollView", why: "消息列表:顶上是条底下的过渡(BarFade),底下垫在输入卡片的玻璃后面"),
        Exemption(file: settingsWindow, kind: "List", why: "系统边栏,照系统的"),
    ] + [
        ("Settings/PreviewSettingsPage", "ScrollView"), ("Settings/HotkeySettingsPage", "Form"), ("Settings/PermissionsSettingsPage", "Form"),
        ("Settings/AlwaysAllowSettingsPage", "Form"), ("Settings/ModelSettingsPage", "Form"), ("Settings/AgentConfigSettingsPage", "Form"),
        ("Settings/TriggersSettingsPage", "Form"), ("Settings/GeneralSettingsPage", "Form"), ("Remote/PhoneSettingsPage", "Form"),
        ("Settings/PluginsSettingsPage", "Form"), ("Settings/WebSettingsPage", "Form"), ("Settings/CalendarSettingsPage", "Form"),
        ("Settings/UsageSettingsPage", "Form"), ("Settings/MemorySettingsPage", "Form"), ("Settings/RoutesSettingsPage", "Form"),
    ].map { Exemption(file: "Sources/Vela/\($0.0).swift", kind: $0.1, why: inSettingsWindow) }

    private final class Scanner: SyntaxVisitor {
        /// 没套渐隐的 SwiftUI 滚动区:种类 → 行号
        var bare: [String: [Int]] = [:]
        var appKit: [Int] = []
        var fades = 0
        private let converter: SourceLocationConverter

        init(tree: SourceFileSyntax) {
            converter = SourceLocationConverter(fileName: "", tree: tree)
            super.init(viewMode: .sourceAccurate)
        }

        override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
            let callee = node.calledExpression.trimmedDescription
            let name = callee.hasPrefix("SwiftUI.") ? String(callee.dropFirst("SwiftUI.".count)) : callee
            let last = callee.components(separatedBy: ".").last ?? callee
            let line = converter.location(for: node.positionAfterSkippingLeadingTrivia).line
            if ScrollFadeScanTests.containers.contains(name), !Self.modifiers(on: node).contains("scrollFade") {
                bare[name, default: []].append(line)
            }
            if callee == "NSScrollView" || last.hasPrefix("scrollable") && last.hasSuffix("TextView") { appKit.append(line) }
            if callee == "ClipViewFade" { fades += 1 }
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

    /// 这份源码里没套渐隐的滚动区:种类 → 行号
    private static func bare(in source: String) -> [String: [Int]] {
        let tree = Parser.parse(source: source)
        let scanner = Scanner(tree: tree)
        scanner.walk(tree)
        guard scanner.appKit.count > scanner.fades else { return scanner.bare }
        return scanner.bare.merging(["AppKit": scanner.appKit]) { $1 }
    }

    @Test("扫描认得没套的滚动区,套了的放过", .timeLimit(.minutes(5)))
    func scannerWorks() {
        #expect(Self.bare(in: "let a = ScrollView { x }\nlet b = ScrollView(.horizontal) { x }.scrollFade(.horizontal)") == ["ScrollView": [1]])
        #expect(Self.bare(in: "let a = ScrollView {\n x\n }\n .padding()\n .scrollFade()") == [:])
        #expect(Self.bare(in: "let a = VStack { ScrollView { x } }.scrollFade()") == ["ScrollView": [1]])
        #expect(Self.bare(in: "let a = Form { x }\nlet b = List(y) { x }\nlet c = TextEditor(text: t)\nlet d = Table(y) { x }")
            == ["Form": [1], "List": [2], "TextEditor": [3], "Table": [4]])
        #expect(Self.bare(in: "enum Form {}\nlet a = Form { x }.formStyle(.grouped).scrollFade()") == [:])
    }

    @Test("扫描按个数对 AppKit 的滚动视图:注释里提到不算,子类与别的工厂方法也认", .timeLimit(.minutes(5)))
    func scannerCountsAppKit() {
        #expect(Self.bare(in: "let a = NSTextView.scrollableTextView()") == ["AppKit": [1]])
        #expect(Self.bare(in: "let a = NSTextView.scrollableTextView()\nlet b = ClipViewFade(a)") == [:])
        #expect(Self.bare(in: "let a = NSScrollView()\n// ClipViewFade(a)") == ["AppKit": [1]])
        #expect(Self.bare(in: "let a = NSScrollView()\nlet b = NSTextView.scrollableDocumentContentTextView()\nlet c = ClipViewFade(a)")
            == ["AppKit": [1, 2]])
        #expect(Self.bare(in: "let a = ComposerTextView.scrollableTextView()") == ["AppKit": [1]])
        #expect(Self.bare(in: "let a = NSTextView.scrollablePlainDocumentContentTextView()") == ["AppKit": [1]])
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
            let name = file.path.replacingOccurrences(of: root.path + "/", with: "")
            for (kind, lines) in Self.bare(in: try String(contentsOf: file, encoding: .utf8)) {
                found["\(name) \(kind)"] = lines
            }
        }
        #expect(scanned > 0, "一个源码文件都没扫到,路径算错了")
        let allowed = Dictionary(uniqueKeysWithValues: Self.exemptions.map { ("\($0.file) \($0.kind)", $0.count) })
        let stray = found.filter { $0.value.count != allowed[$0.key] }
        #expect(stray.isEmpty, "这些滚动区没有渐隐边缘:加 .scrollFade,或写进例外清单:\(stray)")
        // 例外用不上了就删掉
        let unused = allowed.keys.filter { found[$0] == nil }
        #expect(unused.isEmpty, "\(unused)")
        // 设置各页靠窗口那一处统一套:那一处没了,上面那些例外就不成立
        let window = try String(contentsOf: root.appendingPathComponent(Self.settingsWindow), encoding: .utf8)
        #expect(window.contains(".scrollFade(.bottom)"))
    }
}
