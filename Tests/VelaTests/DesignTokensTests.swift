import Foundation
import Testing

/// `DESIGN.md` 与两份生成文件的同步(ADR-0029、ADR-0036 第 3.8 节):Mac 的 `Sources/StatusSurface/DesignTokens.swift`
/// 与手机的 `android/…/ui/theme/DesignTokens.kt` 都必须与文档文件头的令牌一致。
/// 改了 `DESIGN.md` 的数值之后,带 `VELA_WRITE_DESIGN_TOKENS=1` 跑 `swift test --filter DesignTokensTests` 两份一起重新生成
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
        // 写法认不认得两端一个口径:Swift 拒的 Kotlin 也拒
        #expect(throws: DesignTokensGenerator.Unsupported.self) { try DesignTokensKotlinGenerator.render(threeLevels) }
        #expect(throws: DesignTokensGenerator.Unsupported.self) { try DesignTokensKotlinGenerator.render(badCurve) }
        let oddWeight = DesignDoc(entries: [.init(key: "typography.x.fontSize", value: "12px"),
                                            .init(key: "typography.x.fontWeight", value: "450")])
        #expect(throws: DesignTokensGenerator.Unsupported.self) { try DesignTokensKotlinGenerator.render(oddWeight) }
        let overOpaque = DesignDoc(entries: [.init(key: "colors.a", value: "rgba(0, 0, 0, 1.5)")])
        #expect(throws: DesignTokensGenerator.Unsupported.self) { try DesignTokensKotlinGenerator.render(overOpaque) }
        let kotlinKeyword = DesignDoc(entries: [.init(key: "rounded.object", value: "8px")])
        #expect(try DesignTokensKotlinGenerator.render(kotlinKeyword).contains("const val `object`: Float = 8f"))
    }

    @Test("Kotlin 那份认得这份文档用到的全部写法,不依赖 Android 与 Compose")
    func kotlinGeneratorRendersTheDoc() throws {
        let text = try DesignTokensKotlinGenerator.render(Self.readDoc())
        #expect(text.contains("package com.gaozimeng.vela.android.ui.theme"))
        #expect(!text.contains("import "))
        // 颜色是 0xAARRGGBB,不透明度按 255 档取整;名字与 Swift 那份相同
        #expect(text.contains("const val amber: Long = 0xFFFFB340L"))
        #expect(text.contains("const val textSecondary: Long = 0x99FFFFFFL"))
        #expect(text.contains("object Glass {"))
        #expect(text.contains("const val shadeTop: Long = 0x47000000L"))
        #expect(text.contains("const val window: Float = 30f"))
        #expect(text.contains("const val xxl: Float = 24f"))
        #expect(text.contains("val label = FontSpec(size = 11f, weight = 500, monospace = false)"))
        #expect(text.contains("val monoCaption = FontSpec(size = 11f, weight = 400, monospace = true)"))
        #expect(text.contains("val stateChange = MotionSpec(durationMillis = 200, x1 = 0.42f, y1 = 0f, x2 = 0.58f, y2 = 1f)"))
        #expect(text.contains("val surfaceFade = MotionSpec(durationMillis = 350, x1 = 0.42f, y1 = 0f, x2 = 1f, y2 = 1f)"))
        #expect(!text.contains("glassCard"))
    }

    @Test("DesignTokens.swift 与 DESIGN.md 一致:文档改了要重新生成,生成文件不能手改")
    func generatedFileIsUpToDate() throws {
        try Self.checkGenerated(DesignTokensGenerator.render(Self.readDoc()), at: "Sources/StatusSurface/DesignTokens.swift")
    }

    @Test("手机的 DesignTokens.kt 与 DESIGN.md 一致:文档改了要重新生成,生成文件不能手改")
    func kotlinFileIsUpToDate() throws {
        try Self.checkGenerated(DesignTokensKotlinGenerator.render(Self.readDoc()), at: DesignTokensKotlinGenerator.relativePath)
    }

    /// 带 `VELA_WRITE_DESIGN_TOKENS` 时把生成结果写进文件(目录不在就建);不带时只比较
    private static func checkGenerated(_ expected: String, at relativePath: String) throws {
        let url = repoRoot.appendingPathComponent(relativePath)
        if ProcessInfo.processInfo.environment["VELA_WRITE_DESIGN_TOKENS"] != nil {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try expected.write(to: url, atomically: true, encoding: .utf8)
            return
        }
        let actual = try? String(contentsOf: url, encoding: .utf8)
        #expect(actual == expected,
                "\(relativePath) 与 DESIGN.md 对不上(或还没生成):改了文档就带 VELA_WRITE_DESIGN_TOKENS=1 重跑本测试重新生成;这个文件不能手改")
    }
}
