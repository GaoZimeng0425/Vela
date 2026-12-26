import Foundation

/// 把 `DESIGN.md` 文件头的令牌渲染成手机端的 Kotlin 令牌文件(ADR-0036 第 1 节第 7 条、第 3.8 节),
/// 与 Mac 那份 `DesignTokensGenerator` 读同一份 `DesignTokenSet`,组名与常量名两端一样(`DesignTokens.Colors.Glass.shadeTop`)。
/// 只给 Mac 的颜色(`colors.mac.*`)不进这一份。只出纯 Kotlin 常量,不 import 任何 Android 与 Compose 的类:离开 Android 工程也能编译,Compose 主题在它上面包一层
enum DesignTokensKotlinGenerator {
    /// 生成文件在仓库里的位置(相对仓库根)
    static let relativePath = "android/app/src/main/kotlin/com/gaozimeng/vela/android/ui/theme/DesignTokens.kt"
    static let packageName = "com.gaozimeng.vela.android.ui.theme"

    static func render(_ doc: DesignDoc) throws -> String {
        let tokens = try DesignTokenSet(doc)
        var lines: [String] = [
            "// 由 DESIGN.md 文件头的令牌生成,不要手改(ADR-0029、ADR-0036)。",
            "// 改了 DESIGN.md 的数值后,在仓库根重新生成(同一条命令也重新生成 Mac 的 DesignTokens.swift):",
            "// VELA_WRITE_DESIGN_TOKENS=1 swift test --filter DesignTokensTests",
            "",
            "package \(packageName)",
            "",
            "/**",
            " * `DESIGN.md` 里的设计令牌,与 Mac 端的 `DesignTokens.swift` 同一份来源、同样的组名与名字(`shade-top` → `shadeTop`);",
            " * 每个常量上面一行是它在文档里的路径与原值。阴影、按下时的不透明度、细边的宽度只写在文档的正文里,不在这里。",
            " *",
            " * - 颜色是 0xAARRGGBB 的 Long,可以直接交给 Compose 的 `Color(Long)`;不透明度按 255 档取整。",
            " *   只给手机的 `colors.mobile.*` 去掉组名放进 Colors(如 `backdrop`)。",
            " * - 圆角与间距是 dp 的数值(文档里 1px 就是 Mac 上的 1pt,在手机上读作 1dp)。",
            " * - 字号取手机自己的档(文档的 `typography.mobile-*`),名字与 Mac 的档相同:文字档读作 sp、跟着系统字体大小缩放;",
            " *   `icon-` 开头的四档是图标,读作 dp、不随系统字体缩放(`followsFontScale` 为假)。见 DESIGN.md「Mobile (Android)」。",
            " */",
            "object DesignTokens {",
            "    /**",
            "     * 一档字号:size 是手机上的数值,weight 是 100–900 的字重,monospace 为真时用等宽字体;",
            "     * followsFontScale 为真时 size 读作 sp、跟着系统字体大小缩放,为假时读作 dp(图标)",
            "     */",
            "    data class FontSpec(val size: Float, val weight: Int, val monospace: Boolean, val followsFontScale: Boolean)",
            "",
            "    /** 一档动效:时长(毫秒)与三次贝塞尔缓动的两个控制点——CSS 缓动名的标准定义,与 macOS 的同名曲线一致 */",
            "    data class MotionSpec(val durationMillis: Int, val x1: Float, val y1: Float, val x2: Float, val y2: Float)",
            "",
        ]
        lines += try colors(tokens.colors, mobile: tokens.mobileColors)
        lines += lengths(tokens.radius, objectName: "Radius")
        lines += lengths(tokens.spacing, objectName: "Spacing")
        lines += typography(tokens.mobileTypography, mac: tokens.typography)
        lines += motion(tokens.motion)
        lines += ["}", ""]
        return lines.joined(separator: "\n")
    }

    // MARK: - 各组

    /// 两端共用的颜色照文档的先后;`colors.mobile.*` 去掉组名接在最后,与顶层颜色合在一起按转名后的代码名查重——
    /// 同名直接报错,不搞「同名即覆盖」(嵌套组的颜色在各自的 object 里,撞不到顶层)
    private static func colors(_ shared: [DesignTokenSet.ColorToken], mobile: [DesignTokenSet.ColorToken]) throws -> [String] {
        let tokens = shared + mobile
        try DesignTokenSet.checkUnique((shared.filter { $0.group == nil } + mobile).map { ($0.name, $0.key) })
        var lines = ["    object Colors {"]
        var openGroup: String?
        func closeGroup() {
            guard openGroup != nil else { return }
            lines.removeLast()
            lines += ["        }", ""]
            openGroup = nil
        }
        for token in tokens {
            let indent: String
            if let group = token.group, group != DesignTokenSet.mobileGroup {
                if openGroup != group {
                    closeGroup()
                    lines.append("        object \(DesignTokensGenerator.typeCase(group)) {")
                    openGroup = group
                }
                indent = "            "
            } else {
                closeGroup()
                indent = "        "
            }
            lines.append("\(indent)/** \(token.key) · \(token.raw) */")
            lines.append("\(indent)const val \(kotlinName(token.name)): Long = \(argb(token.color))")
            lines.append("")
        }
        closeGroup()
        if lines.count > 1 { lines.removeLast() }
        lines.append("    }")
        lines.append("")
        return lines
    }

    private static func lengths(_ tokens: [DesignTokenSet.LengthToken], objectName: String) -> [String] {
        var lines = ["    object \(objectName) {"]
        for token in tokens {
            lines.append("        /** \(token.key) · \(token.raw) */")
            lines.append("        const val \(kotlinName(token.name)): Float = \(float(token.value))")
        }
        lines.append("    }")
        lines.append("")
        return lines
    }

    /// 字号取手机的档(`typography.mobile-*`),名字与 Mac 的档相同;`icon-` 开头的四档是图标,用 dp、不随系统字体缩放
    private static func typography(_ mobile: [DesignTokenSet.FontToken], mac: [DesignTokenSet.FontToken]) -> [String] {
        let macSizes = Dictionary(uniqueKeysWithValues: mac.map { ($0.name, $0.size) })
        var lines = ["    object Typography {"]
        for token in mobile {
            let followsFontScale = !token.name.hasPrefix("icon-")
            lines.append("        /** \(token.key) · \(token.family) \(shown(token.size))px \(token.weight)"
                + " (Mac 那档 \(shown(macSizes[token.name] ?? 0))px) */")
            lines.append("        val \(kotlinName(token.name)) = FontSpec(size = \(float(token.size)), weight = \(token.weight),"
                + " monospace = \(token.monospaced), followsFontScale = \(followsFontScale))")
        }
        lines.append("    }")
        lines.append("")
        return lines
    }

    private static func motion(_ tokens: [DesignTokenSet.MotionToken]) -> [String] {
        var lines = ["    object Motion {"]
        for token in tokens {
            let points = controlPoints(token.timing).map(float)
            lines.append("        /** motion.\(token.name) · \(token.milliseconds)ms \(token.timing.css) */")
            lines.append("        val \(kotlinName(token.name)) = MotionSpec(durationMillis = \(token.milliseconds),"
                + " x1 = \(points[0]), y1 = \(points[1]), x2 = \(points[2]), y2 = \(points[3]))")
        }
        lines.append("    }")
        return lines
    }

    /// CSS 缓动名的标准控制点;macOS 的 easeIn / easeOut / easeInOut 是同一组
    private static func controlPoints(_ timing: DesignTokenSet.Timing) -> [Double] {
        switch timing {
        case .easeInOut: [0.42, 0, 0.58, 1]
        case .easeOut: [0, 0, 0.58, 1]
        case .easeIn: [0.42, 0, 1, 1]
        case .linear: [0, 0, 1, 1]
        case .bezier(let points): points
        }
    }

    // MARK: - 名字与数值的写法

    /// Kotlin 的硬关键字不能直接当名字,转出来撞上的加反引号
    private static let keywords: Set<String> = [
        "as", "break", "class", "continue", "do", "else", "false", "for", "fun", "if", "in", "interface", "is", "null",
        "object", "package", "return", "super", "this", "throw", "true", "try", "typealias", "typeof", "val", "var",
        "when", "while",
    ]

    static func kotlinName(_ token: String) -> String {
        let name = DesignTokensGenerator.camelCase(token)
        return keywords.contains(name) ? "`\(name)`" : name
    }

    /// 0xAARRGGBB 的 Long 字面量;不透明度按 255 档四舍五入
    static func argb(_ color: DesignDoc.Color) -> String {
        let alpha = Int((color.opacity * 255).rounded())
        return String(format: "0x%02X%02X%02X%02XL", alpha, color.red, color.green, color.blue)
    }

    /// Float 字面量:整数写 `8f`,其余写 `0.42f`
    private static func float(_ value: Double) -> String { "\(shown(value))f" }

    private static func shown(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(value)
    }
}
