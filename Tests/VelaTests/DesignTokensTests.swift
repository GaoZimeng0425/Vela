import Foundation
import Testing

/// `DESIGN.md` 与 `Sources/StatusSurface/DesignTokens.swift` 的同步(ADR-0029):生成文件必须与文档文件头的令牌一致。
/// 改了 `DESIGN.md` 的数值之后,带 `VELA_WRITE_DESIGN_TOKENS=1` 跑 `swift test --filter DesignTokensTests` 重新生成
struct DesignTokensTests {
    /// Tests/VelaTests/本文件 → 仓库根
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static func readDoc() throws -> DesignDoc {
        try DesignDoc.load(from: repoRoot.appendingPathComponent("DESIGN.md"))
    }

    @Test("文档读得出来:文件头的令牌在,颜色与长度都认得,先后顺序保留")
    func designDocIsReadable() throws {
        let doc = try Self.readDoc()
        #expect(doc["colors.amber"] == "#FFB340")
        #expect(doc.color("colors.green") == DesignDoc.Color(red: 48, green: 209, blue: 89, opacity: 1))
        #expect(doc.number("rounded.window") == 30)
        #expect(doc.number("typography.body.fontSize") == 13)
        // rgba 写法的分量本身就是 0–255
        #expect(doc.color("colors.text-secondary") == DesignDoc.Color(red: 255, green: 255, blue: 255, opacity: 0.6))
        #expect(doc.color("colors.amber-tint") == DesignDoc.Color(red: 255, green: 179, blue: 64, opacity: 0.22))
        #expect(doc["colors.glass.shade-bottom"] == "rgba(0, 0, 0, 0.55)")
        #expect(doc.entries.map(\.key).prefix(3) == ["version", "name", "description"])
        #expect(doc.color("colors.nope") == nil)
    }

    @Test("生成器认得这份文档用到的全部写法")
    func generatorRendersTheDoc() throws {
        let text = try DesignTokensGenerator.render(Self.readDoc())
        // 每种各抽查一样:颜色不丢精度、嵌套的组成嵌套的枚举、圆角是 CGFloat、等宽字体带 design、动效有 Animation 与时长两份
        #expect(text.contains("public static let amber = Color(.sRGB, red: 255 / 255, green: 179 / 255, blue: 64 / 255, opacity: 1.0)"))
        #expect(text.contains("public enum Glass {"))
        #expect(text.contains("public static let shadeTop = Color(.sRGB, red: 0 / 255, green: 0 / 255, blue: 0 / 255, opacity: 0.28)"))
        #expect(text.contains("public static let window: CGFloat = 30"))
        #expect(text.contains("public static let xxl: CGFloat = 24"))
        #expect(text.contains("public static let label = Font.system(size: 11, weight: .medium)"))
        #expect(text.contains("public static let monoCaption = Font.system(size: 11, weight: .regular, design: .monospaced)"))
        #expect(text.contains("public static let title = Font.system(size: 17, weight: .semibold)"))
        #expect(text.contains("public static let monoSize: CGFloat = 12"))
        #expect(text.contains("public static let stateChange = Animation.easeInOut(duration: 0.2)"))
        #expect(text.contains("public static let surfaceFade = Animation.easeIn(duration: 0.35)"))
        #expect(text.contains("public static let surfaceFadeDuration: TimeInterval = 0.35"))
        // components 不生成
        #expect(!text.contains("glassCard"))
    }

    @Test("生成器撞上不认识的写法就报出是哪个令牌,不悄悄跳过")
    func generatorRejectsUnknownShapes() throws {
        let threeLevels = DesignDoc(entries: [.init(key: "colors.a.b.c", value: "#000000")])
        #expect(throws: DesignTokensGenerator.Unsupported.self) { try DesignTokensGenerator.render(threeLevels) }
        let badCurve = DesignDoc(entries: [.init(key: "motion.pop.duration", value: "200ms"),
                                           .init(key: "motion.pop.timingFunction", value: "cubic-bezier(0, 0, 1, 1)")])
        #expect(throws: DesignTokensGenerator.Unsupported.self) { try DesignTokensGenerator.render(badCurve) }
        let keyword = DesignDoc(entries: [.init(key: "rounded.default", value: "8px")])
        #expect(try DesignTokensGenerator.render(keyword).contains("public static let `default`: CGFloat = 8"))
    }

    @Test("DesignTokens.swift 与 DESIGN.md 一致:文档改了要重新生成,生成文件不能手改")
    func generatedFileIsUpToDate() throws {
        let expected = try DesignTokensGenerator.render(Self.readDoc())
        let url = Self.repoRoot.appendingPathComponent("Sources/StatusSurface/DesignTokens.swift")
        if ProcessInfo.processInfo.environment["VELA_WRITE_DESIGN_TOKENS"] != nil {
            try expected.write(to: url, atomically: true, encoding: .utf8)
            return
        }
        let actual = try String(contentsOf: url, encoding: .utf8)
        #expect(actual == expected,
                "DesignTokens.swift 与 DESIGN.md 对不上:改了文档就带 VELA_WRITE_DESIGN_TOKENS=1 重跑本测试重新生成;这个文件不能手改")
    }
}
