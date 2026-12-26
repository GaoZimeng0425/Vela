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
        #expect(text.contains("public static let travel = Animation.timingCurve(0.2, 0, 0, 1, duration: 0.3)"))
        #expect(text.contains("public static let travelCurve = UnitCurve.bezier(startControlPoint: UnitPoint(x: 0.2, y: 0),"))
        // components 不生成;只给手机的令牌(colors.mobile.*、typography.mobile-*)也不生成
        #expect(!text.contains("glassCard"))
        #expect(!text.contains("backdrop"))
        #expect(!text.contains("mobile"))
        // 只给 Mac 的颜色(colors.mac.*)自成一组
        #expect(text.contains("public enum Mac {"))
        #expect(text.contains("public static let glassVeilDark = Color(.sRGB, red: 0 / 255, green: 0 / 255, blue: 0 / 255, opacity: 0.6)"))
        #expect(text.contains("public static let amberLight = Color(.sRGB, red: 125 / 255, green: 80 / 255, blue: 0 / 255, opacity: 1.0)"))
    }

    @Test("生成器撞上不认识的写法就报出是哪个令牌,不悄悄跳过")
    func generatorRejectsUnknownShapes() throws {
        let threeLevels = DesignDoc(entries: [.init(key: "colors.a.b.c", value: "#000000")])
        #expect(throws: DesignTokensGenerator.Unsupported.self) { try DesignTokensGenerator.render(threeLevels) }
        let badCurve = DesignDoc(entries: [.init(key: "motion.pop.duration", value: "200ms"),
                                           .init(key: "motion.pop.timingFunction", value: "cubic-bezier(0, 0, 1, 1.5)")]) // 出界 = 回弹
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
        // 下面这些两端都要报出来
        func motion(_ duration: String) -> DesignDoc {
            DesignDoc(entries: [.init(key: "motion.pop.duration", value: duration), .init(key: "motion.pop.timingFunction", value: "ease-in")])
        }
        func font(_ name: String) -> [DesignDoc.Entry] {
            [.init(key: "typography.\(name).fontSize", value: "12px"), .init(key: "typography.\(name).fontWeight", value: "400")]
        }
        let rejected: [(String, DesignDoc)] = [
            ("小数毫秒", motion("200.5ms")),
            ("时长过长", motion("10001ms")),
            ("时长不写单位", motion("200")),
            ("名字大写", DesignDoc(entries: [.init(key: "rounded.Big", value: "8px")])),
            ("名字数字打头", DesignDoc(entries: [.init(key: "spacing.2x", value: "8px")])),
            ("组名带下划线", DesignDoc(entries: [.init(key: "colors.glass_x.a", value: "#000000")])),
            ("转成代码名后重名", DesignDoc(entries: [.init(key: "colors.a-b", value: "#000000"), .init(key: "colors.a--b", value: "#FFFFFF")])),
            ("组的代码名重名", DesignDoc(entries: [.init(key: "colors.a-b.x", value: "#000000"),
                                            .init(key: "colors.a--b.y", value: "#FFFFFF")])),
            ("rgba 分量是 nan", DesignDoc(entries: [.init(key: "colors.a", value: "rgba(nan, 0, 0, 1)")])),
            ("时长是负数", motion("-200ms")),
            ("字号是 inf", DesignDoc(entries: [.init(key: "typography.x.fontSize", value: "infpx"),
                                            .init(key: "typography.x.fontWeight", value: "400")])),
            ("圆角是负数", DesignDoc(entries: [.init(key: "rounded.sm", value: "-8px")])),
            ("圆角超过上限", DesignDoc(entries: [.init(key: "rounded.sm", value: "10001px")])),
            ("手机缺一档字号", DesignDoc(entries: font("body"))),
            ("手机多一档字号", DesignDoc(entries: font("body") + font("mobile-body") + font("mobile-lead"))),
            ("圆角没有手机专用的档", DesignDoc(entries: [.init(key: "rounded.mobile-sm", value: "8px")])),
            ("顶层的 mobile- 颜色", DesignDoc(entries: [.init(key: "colors.mobile-page", value: "#000000")])),
            ("顶层的 mac- 颜色", DesignDoc(entries: [.init(key: "colors.mac-glass", value: "#000000")])),
            ("圆角没有 Mac 专用的档", DesignDoc(entries: [.init(key: "rounded.mac-sm", value: "8px")])),
            ("动效没有 Mac 专用的档", DesignDoc(entries: [.init(key: "motion.mac-pop.duration", value: "200ms"),
                                                  .init(key: "motion.mac-pop.timingFunction", value: "ease-in")])),
        ]
        for (reason, doc) in rejected {
            #expect(throws: DesignTokensGenerator.Unsupported.self, "\(reason)") { try DesignTokensGenerator.render(doc) }
            #expect(throws: DesignTokensGenerator.Unsupported.self, "\(reason)") { try DesignTokensKotlinGenerator.render(doc) }
        }
        // 手机颜色与顶层同名:Swift 那份不收手机的颜色、照旧出 amber;Kotlin 那份两个都进 Colors,同名报错
        let mobileClash = DesignDoc(entries: [.init(key: "colors.amber", value: "#FFB340"),
                                              .init(key: "colors.mobile.amber", value: "#000000")])
        #expect(try DesignTokensGenerator.render(mobileClash)
            .contains("public static let amber = Color(.sRGB, red: 255 / 255, green: 179 / 255, blue: 64 / 255, opacity: 1.0)"))
        #expect(throws: DesignTokensGenerator.Unsupported.self) { try DesignTokensKotlinGenerator.render(mobileClash) }
        // 只给 Mac 的颜色:Swift 那份收成一组,Kotlin 那份当它不存在,连同名也不算撞
        let macOnly = DesignDoc(entries: [.init(key: "colors.amber", value: "#FFB340"), .init(key: "colors.mac.amber", value: "#7D5000")])
        let macSwift = try DesignTokensGenerator.render(macOnly)
        #expect(macSwift.contains("        public enum Mac {\n            /// colors.mac.amber · #7D5000\n"))
        let macKotlin = try DesignTokensKotlinGenerator.render(macOnly)
        #expect(macKotlin.contains("const val amber: Long = 0xFFFFB340L"))
        #expect(!macKotlin.contains("7D5000") && !macKotlin.contains("object Mac"))
        // 一档对一档就收:Mac 那份只出 body,Kotlin 那份的 body 取手机的值
        let paired = DesignDoc(entries: font("body") + [.init(key: "typography.mobile-body.fontSize", value: "16px"),
                                                        .init(key: "typography.mobile-body.fontWeight", value: "400")])
        #expect(try DesignTokensGenerator.render(paired).contains("Font.system(size: 12, weight: .regular)"))
        #expect(try DesignTokensKotlinGenerator.render(paired)
            .contains("val body = FontSpec(size = 16f, weight = 400, monospace = false, followsFontScale = true)"))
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
        // 只给手机的颜色去掉组名放进 Colors;嵌套组的末尾不留空行
        #expect(text.contains("const val backdrop: Long = 0xFF000000L"))
        #expect(text.contains("const val edge: Long = 0x1AFFFFFFL\n        }"))
        // 字号取手机的档、名字同 Mac;文字档跟着系统字体缩放,图标档不跟
        #expect(text.contains("val label = FontSpec(size = 14f, weight = 500, monospace = false, followsFontScale = true)"))
        #expect(text.contains("val monoCaption = FontSpec(size = 14f, weight = 400, monospace = true, followsFontScale = true)"))
        #expect(text.contains("val body = FontSpec(size = 16f, weight = 400, monospace = false, followsFontScale = true)"))
        #expect(text.contains("val title = FontSpec(size = 20f, weight = 600, monospace = false, followsFontScale = true)"))
        #expect(text.contains("val iconLg = FontSpec(size = 21f, weight = 500, monospace = false, followsFontScale = false)"))
        #expect(!text.contains("mobileBody"))
        #expect(!text.contains("colors.mac."))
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
