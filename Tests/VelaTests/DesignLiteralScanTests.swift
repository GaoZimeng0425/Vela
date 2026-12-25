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
/// 间距与留白、控件的宽高、描边宽度、投影不扫:`DESIGN.md` 里没有对应的令牌,或者只作参照。
///
/// 另扫「只在深色底上成立」的颜色(ADR-0027 第 13 节):界面跟随系统深浅色,颜色只从 `SurfaceColors` 取——
/// - 固定色:`DesignTokens.Colors.…`(手机与 Mac 共用的固定值)、`Color.white`、`.foregroundStyle(.white)` 这类
/// - 固定外观:`.environment(\.colorScheme, …)`、`preferredColorScheme(…)`、`NSAppearance(named: …)`
///
/// 还扫系统的二级色(`.secondary`):它在浅色的玻璃上只有约 3 比 1,说明文字一律用 `SurfaceColors.secondaryText`;
/// 与系统的材质(`.ultraThickMaterial` 这类):窗口与卡的底只有 Liquid Glass 一种(ADR-0027 第 14 节)
struct DesignLiteralScanTests {
    /// 固定色与固定外观的例外:哪个文件、哪条规则、为什么
    private static let exemptions: [(file: String, rule: String, why: String)] = [
        ("Sources/StatusSurface/SurfaceColors.swift", "固定色", "令牌在这里对到两种外观,别处都从它取"),
        ("Sources/Vela/Chat/VoiceInputButton.swift", "固定色", "声纹条压在录音色上,两种外观都是白的"),
        ("Sources/Vela/Settings/PreviewSettingsPage.swift", "固定外观", "界面预览页首可以把样例换成浅色或深色看"),
        ("Sources/Vela/ImageViewer/ImageViewerCenter.swift", "固定外观", "大图层固定深色:黑底在两种外观下都一样,上面的字要用深色下的那套"),
    ]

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
            recordFixedAppearance(node)
            return .visitChildren
        }

        /// 拿颜色当参数的修饰符:省了类型名的 `.white` 在这几个里就是 `Color.white`
        private static let paints: Set<String> = ["foregroundStyle", "foregroundColor", "fill", "background", "stroke", "strokeBorder", "overlay", "tint"]

        private static let materials: Set<String> = ["ultraThinMaterial", "thinMaterial", "regularMaterial", "thickMaterial", "ultraThickMaterial"]

        private func recordFixedAppearance(_ node: FunctionCallExprSyntax) {
            let name = node.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text ?? node.calledExpression.trimmedDescription
            let arguments = node.arguments.map { ($0.label?.text, $0.expression.trimmedDescription) }
            if Self.paints.contains(name), arguments.contains(where: { $0.1 == ".white" }) { record("固定色", "\(name)(.white)", node) }
            if name == "environment", arguments.first?.1 == "\\.colorScheme" { record("固定外观", "environment(\\.colorScheme)", node) }
            if name == "preferredColorScheme" { record("固定外观", name, node) }
            if Self.paints.contains(name) || name == "ForegroundColor", arguments.contains(where: { $0.1 == ".secondary" }) {
                record("二级色", "\(name)(.secondary)", node)
            }
            if name == "NSAppearance", arguments.first?.0 == "named" { record("固定外观", "NSAppearance(named:)", node) }
        }

        override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
            let written = node.trimmedDescription
            if written == "DesignTokens.Colors" || written == "Color.white" { record("固定色", written, node) }
            if Self.materials.contains(node.declName.baseName.text) { record("材质", node.declName.baseName.text, node) }
            if written == "Color.secondary" || written == "HierarchicalShapeStyle.secondary" { record("二级色", written, node) }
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
        #expect(scanner.hits.filter { $0.rule != "固定色" }.map(\.value)
            == ["systemFont(ofSize: 13)", "FontSize(12)", "Color(white: 0.17)", ".cornerRadius = 8"])
    }

    @Test("固定色与固定外观认得出;画在任意桌面上的 NSColor.white、跟着外观走的写法不误报", .timeLimit(.minutes(1)))
    func scannerKnowsFixedColors() {
        let source = """
        let a = Text("甲").foregroundStyle(DesignTokens.Colors.Glass.edge)
        let b = Circle().fill(Color.white.opacity(lit ? 0.75 : 0.30))
        let c = Image(nsImage: logo).foregroundStyle(.white)
        let d = view.environment(\\.colorScheme, .dark)
        window.appearance = NSAppearance(named: .darkAqua)
        NSColor.white.withAlphaComponent(alpha).setStroke()
        let e = tinted(symbol, .white)
        let f = Text("乙").foregroundStyle(SurfaceColors.amber).font(DesignTokens.Typography.body)
        let g = view.environment(\\.openURL, action)
        let h = Text("丙").foregroundStyle(on ? Color.primary : Color.secondary)
        let i = Text("丁").foregroundStyle(.secondary)
        let j = shape.fill(.ultraThickMaterial)
        """
        let tree = Parser.parse(source: source)
        let scanner = Scanner(file: "探针.swift", tree: tree)
        scanner.walk(tree)
        #expect(scanner.hits.map(\.value) == ["DesignTokens.Colors", "Color.white", "foregroundStyle(.white)", "environment(\\.colorScheme)",
                                              "NSAppearance(named:)", "Color.secondary", "foregroundStyle(.secondary)", "ultraThickMaterial"])
    }

    @Test("界面代码不写死颜色与外观:颜色只从 SurfaceColors 取,深浅跟着系统走", .timeLimit(.minutes(5)))
    func noFixedColorsOutsideSurfaceColors() throws {
        let hits = try Self.sourceHits.get().filter { $0.rule == "固定色" || $0.rule == "固定外观" }
        let stray = hits.filter { hit in !Self.exemptions.contains { $0.file == hit.file && $0.rule == hit.rule } }
        #expect(stray.isEmpty, Comment(rawValue: "只在一种外观下成立的颜色 \(stray.count) 处,换成 SurfaceColors 里对应的:\n"
                + stray.map(\.description).joined(separator: "\n")))
        // 例外用不上了就删掉,别留着放行以后写进来的
        let unused = Self.exemptions.filter { exemption in !hits.contains { $0.file == exemption.file && $0.rule == exemption.rule } }
        #expect(unused.isEmpty, "\(unused)")
    }

    /// 右上角的关闭键是例外,每个文件最多一处:feature/hig-windows 正把它换成系统的关闭键,合进来这一行就没了,到时删掉这张表
    private static let closeKeys = ["Sources/Vela/Chat/ChatView.swift": 1, "Sources/Vela/TaskPanel/TaskPanelViews.swift": 1]

    @Test("界面代码不用系统的二级色:说明文字都从 SurfaceColors.secondaryText 取", .timeLimit(.minutes(5)))
    func noSystemSecondary() throws {
        let hits = try Self.sourceHits.get().filter { $0.rule == "二级色" && $0.file != "Sources/StatusSurface/SurfaceColors.swift" }
        let stray = Dictionary(grouping: hits, by: \.file).filter { $0.value.count > Self.closeKeys[$0.key, default: 0] }.values.joined()
        #expect(stray.isEmpty, Comment(rawValue: "系统的二级色 \(stray.count) 处,换成 SurfaceColors.secondaryText:\n"
                + stray.map(\.description).sorted().joined(separator: "\n")))
    }

    @Test("界面代码不拿系统材质当底:窗口与卡只有 Liquid Glass 一种", .timeLimit(.minutes(5)))
    func noMaterials() throws {
        let hits = try Self.sourceHits.get().filter { $0.rule == "材质" }
        #expect(hits.isEmpty, "\(hits)")
    }

    @Test("源码里不写死字号、圆角、白阶:这三类数值只从 DesignTokens.swift 来", .timeLimit(.minutes(5)))
    func noStyleLiteralsOutsideTokens() throws {
        let hits = try Self.sourceHits.get().filter { !["固定色", "固定外观", "二级色", "材质"].contains($0.rule) }
        let report = Comment(rawValue: "写死的样式数值 \(hits.count) 处,换成 DesignTokens 里对应的令牌:\n"
            + hits.map(\.description).joined(separator: "\n"))
        #expect(hits.isEmpty, report)
    }

    /// 扫一遍要十几秒,两条测试共用同一份结果
    private static let sourceHits = Result { try scanSources() }

    /// 只查改过的(例外名单里的照查,名单过时了要报):`git feat-test` 会给出改了哪些文件(一行一个)。
    /// 没给,或规矩本身(本文件)改了,就全查
    private static let changedFiles: Set<String>? = {
        guard let given = ProcessInfo.processInfo.environment["VELA_CHANGED_FILES"] else { return nil }
        let files = Set(given.split(separator: "\n").map(String.init))
        return files.contains("Tests/VelaTests/DesignLiteralScanTests.swift") ? nil : files.union(exemptions.map(\.file))
    }()

    /// 扫 `Sources/` 里除生成文件以外的源码文件
    private static func scanSources() throws -> [Hit] {
        let root = URL(fileURLWithPath: #filePath) // Tests/VelaTests/本文件 → 仓库根;feat-test 读:Sources/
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
            if let changedFiles, !changedFiles.contains(name) { continue }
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
        return hits
    }
}
