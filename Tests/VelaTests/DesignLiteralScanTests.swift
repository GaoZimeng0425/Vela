import Foundation
import SwiftParser
import SwiftParserDiagnostics
import SwiftSyntax
import Testing

/// 扫 `Sources/` 里写死的样式数值(ADR-0029):字号、圆角、白阶三类只能来自生成的 `DesignTokens.swift`——
/// 写在界面代码里,或写在具名常量的定义里,都算违规;要加新的一档,先给 `DESIGN.md` 加令牌。
/// 同一个数值换一种写法也算:
/// - 字号:SwiftUI 的 `system(size:)`、AppKit 的 `systemFont(ofSize:)`、markdown 主题的 `FontSize(12)`
/// - 圆角:`cornerRadius:` 这个参数名,与 AppKit 那侧的赋值 `layer?.cornerRadius = 8`
/// - 白阶:`Color.white.opacity(…)` 与 `Color(white: …)`
/// 只认直接写出的数字,三元表达式里的(如按下时的 `0.65 : 1`、打点动画的相位)先不管。
/// 间距与留白、控件的宽高、描边宽度、投影不扫:`DESIGN.md` 里没有对应的令牌,或者只作参照
struct DesignLiteralScanTests {
    struct Hit: CustomStringConvertible {
        let rule: String
        let value: String
        let file: String
        let line: Int

        var description: String { "\(rule) \(value) · \(file):\(line)" }
    }

    final class Scanner: SyntaxVisitor {
        var hits: [Hit] = []
        let file: String
        let converter: SourceLocationConverter

        init(file: String, tree: SourceFileSyntax) {
            self.file = file
            self.converter = SourceLocationConverter(fileName: file, tree: tree)
            super.init(viewMode: .sourceAccurate)
        }

        private func record(_ rule: String, _ value: String, _ node: some SyntaxProtocol) {
            let line = converter.location(for: node.positionAfterSkippingLeadingTrivia).line
            hits.append(Hit(rule: rule, value: value, file: file, line: line))
        }

        override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
            let callee = node.calledExpression.trimmedDescription
            for argument in node.arguments {
                guard let value = Self.literal(argument.expression) else { continue }
                let label = argument.label?.text
                if callee.hasSuffix("system"), label == "size" { record("字号", "system(size: \(value))", node) }
                if callee.hasSuffix("systemFont"), label == "ofSize" { record("字号", "systemFont(ofSize: \(value))", node) }
                if callee.hasSuffix("FontSize"), label == nil { record("字号", "FontSize(\(value))", node) }
                if label == "cornerRadius" { record("圆角", "cornerRadius: \(value)", node) }
                if callee.hasSuffix("white.opacity") { record("白阶", "white.opacity(\(value))", node) }
                if callee.hasSuffix("Color"), label == "white" { record("白阶", "Color(white: \(value))", node) }
            }
            return .visitChildren
        }

        override func visit(_ node: SequenceExprSyntax) -> SyntaxVisitorContinueKind {
            // AppKit 那侧给图层设圆角:view.layer?.cornerRadius = 8。
            // 没有类型信息,解析器不把赋值折叠成中缀节点,留成「左值 = 右值」三个元素的序列
            let elements = Array(node.elements)
            guard elements.count == 3, elements[1].trimmedDescription == "=",
                  elements[0].trimmedDescription.hasSuffix(".cornerRadius"),
                  let value = Self.literal(elements[2]) else { return .visitChildren }
            record("圆角", ".cornerRadius = \(value)", node)
            return .visitChildren
        }

        static func literal(_ expression: ExprSyntax) -> String? {
            if let integer = expression.as(IntegerLiteralExprSyntax.self) { return integer.literal.text }
            if let float = expression.as(FloatLiteralExprSyntax.self) { return float.literal.text }
            return nil
        }
    }

    @Test("换一种写法也逃不掉:扫描认得 AppKit 与 markdown 主题的字号、图层的圆角、Color(white:)", .timeLimit(.minutes(1)))
    func scannerKnowsTheOtherSpellings() {
        let source = """
        import AppKit
        import SwiftUI
        let a = NSFont.systemFont(ofSize: 13)
        let b = FontSize(12)
        let c = FontSize(.em(0.85))
        let d = NSColor(white: 0.17, alpha: 1)
        view.layer?.cornerRadius = 8
        view.layer?.cornerRadius = radius
        let e = Color.white.opacity(canSend ? 0.20 : 0.07)
        """
        let tree = Parser.parse(source: source)
        let scanner = Scanner(file: "探针.swift", tree: tree)
        scanner.walk(tree)
        #expect(scanner.hits.map(\.value) == ["systemFont(ofSize: 13)", "FontSize(12)", "Color(white: 0.17)", ".cornerRadius = 8"])
    }

    @Test("源码里不写死字号、圆角、白阶:这三类数值只从 DesignTokens.swift 来", .timeLimit(.minutes(1)))
    func noStyleLiteralsOutsideTokens() throws {
        let root = URL(fileURLWithPath: #filePath)  // Tests/VelaTests/本文件 → 仓库根
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appendingPathComponent("Sources")
        let generated = sources.appendingPathComponent("StatusSurface/DesignTokens.swift").standardizedFileURL

        let enumerator = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
        var files: [URL] = []
        while let element = enumerator?.nextObject() as? URL {
            if element.pathExtension == "swift", element.standardizedFileURL != generated { files.append(element) }
        }
        files.sort { $0.path < $1.path }

        var hits: [Hit] = []
        var unparsable: [String] = []
        for file in files {
            let name = file.path.replacingOccurrences(of: root.path + "/", with: "")
            let tree = Parser.parse(source: try String(contentsOf: file, encoding: .utf8))
            if ParseDiagnosticsGenerator.diagnostics(for: tree).contains(where: { $0.diagMessage.severity == .error }) {
                unparsable.append(name)
                continue
            }
            let scanner = Scanner(file: name, tree: tree)
            scanner.walk(tree)
            hits += scanner.hits
        }
        #expect(!files.isEmpty, "一个源码文件都没扫到,路径算错了")
        #expect(unparsable.isEmpty, "这些文件解析不了,扫描结果不可信:\(unparsable.joined(separator: "、"))")
        let report = Comment(rawValue: "写死的样式数值 \(hits.count) 处,换成 DesignTokens 里对应的令牌:\n"
            + hits.map(\.description).joined(separator: "\n"))
        #expect(hits.isEmpty, report)
    }
}
