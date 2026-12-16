import Foundation
import SwiftParser
import SwiftParserDiagnostics
import SwiftSyntax
import Testing

/// 扫 `Sources/` 里写死的样式数值(ADR-0029):字号(`system(size:)`)、圆角(`cornerRadius:`)、白阶(`Color.white.opacity`)三类
/// 只能来自生成的 `DesignTokens.swift`——写在界面代码里,或写在具名常量的定义里,都算违规;要加新的一档,先给 `DESIGN.md` 加令牌。
/// 只认直接写出的数字,三元表达式里的(如按下时的 `0.65 : 1`)先不管。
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

        override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
            let callee = node.calledExpression.trimmedDescription
            let line = converter.location(for: node.positionAfterSkippingLeadingTrivia).line
            for argument in node.arguments {
                guard let value = Self.literal(argument.expression) else { continue }
                let label = argument.label?.text
                if callee.hasSuffix("system"), label == "size" {
                    hits.append(Hit(rule: "字号", value: "system(size: \(value))", file: file, line: line))
                }
                if label == "cornerRadius" {
                    hits.append(Hit(rule: "圆角", value: "cornerRadius: \(value)", file: file, line: line))
                }
                if callee.hasSuffix("white.opacity") {
                    hits.append(Hit(rule: "白阶", value: "white.opacity(\(value))", file: file, line: line))
                }
            }
            return .visitChildren
        }

        static func literal(_ expression: ExprSyntax) -> String? {
            if let integer = expression.as(IntegerLiteralExprSyntax.self) { return integer.literal.text }
            if let float = expression.as(FloatLiteralExprSyntax.self) { return float.literal.text }
            return nil
        }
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
