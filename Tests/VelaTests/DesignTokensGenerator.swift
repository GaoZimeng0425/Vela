import Foundation

/// 读 `DESIGN.md` 文件头的 YAML,拍平成「路径 → 原始字符串」(如 `colors.glass.shade-top`),保留文件里的先后顺序。
/// 按缩进逐层拍平,几层都认;值只认引号里的颜色、长度与不带引号的数字。
/// 列表(`- 项`)会被静默忽略——这份文件不用列表,要加之前先改这里
struct DesignDoc {
    struct Entry {
        let key: String
        let value: String
    }

    /// 颜色令牌拆开的分量:0–255 的整数与 0–1 的不透明度
    struct Color: Equatable {
        var red: Int
        var green: Int
        var blue: Int
        var opacity: Double
    }

    let entries: [Entry]

    static func load(from url: URL) throws -> DesignDoc {
        let text = try String(contentsOf: url, encoding: .utf8)
        return DesignDoc(entries: flatten(frontMatter(of: text)))
    }

    var tokens: [String: String] {
        Dictionary(entries.map { ($0.key, $0.value) }, uniquingKeysWith: { first, _ in first })
    }

    subscript(key: String) -> String? { tokens[key] }

    static func frontMatter(of text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let first = lines.firstIndex(of: "---"), let last = lines.dropFirst(first + 1).firstIndex(of: "---") else { return "" }
        return lines[(first + 1)..<last].joined(separator: "\n")
    }

    static func flatten(_ yaml: String) -> [Entry] {
        var stack: [(indent: Int, key: String)] = []
        var result: [Entry] = []
        for raw in yaml.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            let content = line.trimmingCharacters(in: .whitespaces)
            guard !content.isEmpty, !content.hasPrefix("#") else { continue }
            let indent = line.count - content.count
            while let top = stack.last, top.indent >= indent { stack.removeLast() }
            let parts = content.split(separator: ":", maxSplits: 1).map(String.init)
            let key = parts[0]
            let value = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
            if value.isEmpty {
                stack.append((indent, key))
            } else {
                let path = (stack.map(\.key) + [key]).joined(separator: ".")
                result.append(Entry(key: path, value: value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))))
            }
        }
        return result
    }

    /// 颜色令牌:认 `#RRGGBB` 与 CSS 写法的 `rgba(r, g, b, a)`(分量本身就是 0–255);认不出的是 nil,让它报出来,而不是悄悄当成 0
    /// nan、无穷、大到装不进整数的分量都算认不出(`Int(exactly:)` 对它们返回 nil,不会在整型转换处崩)
    func color(_ key: String) -> Color? {
        guard let value = self[key] else { return nil }
        if value.hasPrefix("#"), value.count == 7, let number = UInt32(value.dropFirst(), radix: 16) {
            return Color(red: Int(number >> 16 & 0xFF), green: Int(number >> 8 & 0xFF), blue: Int(number & 0xFF), opacity: 1)
        }
        let parts = value.trimmingCharacters(in: CharacterSet(charactersIn: "rgba()"))
            .split(separator: ",").map { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 4, let red = parts[0], let green = parts[1], let blue = parts[2], let alpha = parts[3],
              let red255 = Int(exactly: red.rounded()), let green255 = Int(exactly: green.rounded()),
              let blue255 = Int(exactly: blue.rounded()) else { return nil }
        return Color(red: red255, green: green255, blue: blue255, opacity: alpha)
    }

    /// 长度令牌(去掉 px)与不带单位的数字;认不出的是 nil
    func number(_ key: String) -> Double? {
        Double(self[key]?.replacingOccurrences(of: "px", with: "") ?? "")
    }
}

/// 文件头的令牌按组解析、校验好的样子(ADR-0029 第 3 节的映射,ADR-0036 第 3.8 节加了 Kotlin 一份)。
/// Swift 与 Kotlin 两份生成文件都从这里取:写法认不认得、名字合不合规、有没有重名,只在这里判一次,两份不会一份收一份拒。
/// 手机专用的令牌带 `mobile` 记号(`colors.mobile.*`、`typography.mobile-*`),单独放,只有 Kotlin 那份用;
/// Mac 专用的颜色在 `colors.mac.*`,同样单独放,只有 Swift 那份用。
/// `components` 不解析——它是文档里的组合说明,没有独立的数值
struct DesignTokenSet {
    struct ColorToken {
        /// 文档里的路径与原值,如 `colors.glass.shade-top` 与 `rgba(0, 0, 0, 0.28)`
        let key: String
        let raw: String
        /// 嵌套的组名(`glass`);顶层的颜色是 nil
        let group: String?
        let name: String
        let color: DesignDoc.Color
    }

    struct LengthToken {
        let key: String
        let raw: String
        let name: String
        let value: Double
    }

    struct FontToken {
        /// 文档里的路径(`typography.mobile-body`);name 是去掉 `mobile-` 之后的档名(`body`)
        let key: String
        let name: String
        let family: String
        let size: Double
        /// 100–900,整百
        let weight: Int
        var monospaced: Bool { family.lowercased().contains("mono") }
    }

    /// CSS 的缓动名或 `cubic-bezier(x1, y1, x2, y2)`;两端各自对应到自己的曲线
    enum Timing: Equatable {
        case easeInOut, easeOut, easeIn, linear
        case bezier([Double])

        private static let names: [String: Timing] = ["ease-in-out": .easeInOut, "ease-out": .easeOut, "ease-in": .easeIn, "linear": .linear]

        /// 控制点都要在 0–1 里:出了界就是回弹,DESIGN.md「动效」不收
        init?(css: String) {
            if let named = Self.names[css] {
                self = named
                return
            }
            guard css.hasPrefix("cubic-bezier("), css.hasSuffix(")") else { return nil }
            let parts = css.dropFirst("cubic-bezier(".count).dropLast().split(separator: ",", omittingEmptySubsequences: false)
            let points = parts.compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard parts.count == 4, points.count == 4, points.allSatisfy((0...1).contains) else { return nil }
            self = .bezier(points)
        }

        var css: String {
            if case .bezier(let points) = self {
                return "cubic-bezier(" + points.map { String(format: "%g", $0) }.joined(separator: ", ") + ")"
            }
            return Self.names.first { $0.value == self }!.key
        }
    }

    struct MotionToken {
        let name: String
        /// 整数毫秒,0–10000
        let milliseconds: Int
        let timing: Timing
    }

    /// 两端共用的颜色
    let colors: [ColorToken]
    /// `colors.mobile.*`:只给手机的颜色
    let mobileColors: [ColorToken]
    /// `colors.mac.*`:只给 Mac 的颜色
    let macColors: [ColorToken]
    let radius: [LengthToken]
    let spacing: [LengthToken]
    /// Mac 的字号档
    let typography: [FontToken]
    /// `typography.mobile-*`:手机的字号档,与 `typography` 一档对一档(档名相同的集合)
    let mobileTypography: [FontToken]
    let motion: [MotionToken]

    static let mobileGroup = "mobile"
    static let mobilePrefix = "mobile-"
    static let macGroup = "mac"

    /// 名字带着「只给一端」的记号。颜色按组认(`colors.mobile.*`、`colors.mac.*`),手机的字号档按前缀认,别处都不许出现
    private static func isPlatformMarked(_ name: String) -> Bool {
        name.hasPrefix(mobileGroup) || name == macGroup || name.hasPrefix("\(macGroup)-")
    }

    init(_ doc: DesignDoc) throws {
        let allColors = try Self.colors(doc)
        colors = allColors.filter { $0.group != Self.mobileGroup && $0.group != Self.macGroup }
        mobileColors = allColors.filter { $0.group == Self.mobileGroup }
        macColors = allColors.filter { $0.group == Self.macGroup }
        radius = try Self.lengths(doc, group: "rounded")
        spacing = try Self.lengths(doc, group: "spacing")
        let fonts = try Self.fonts(doc)
        typography = fonts.filter { $0.key == "typography.\($0.name)" }
        mobileTypography = fonts.filter { $0.key != "typography.\($0.name)" }
        motion = try Self.records(doc, group: "motion").map { name, fields in
            guard let duration = fields["duration"], duration.hasSuffix("ms"),
                  let milliseconds = Int(duration.dropLast(2)), (0...10_000).contains(milliseconds),
                  let timing = fields["timingFunction"] else { throw Unsupported(key: "motion.\(name).duration") }
            guard let curve = Timing(css: timing) else { throw Unsupported(key: "motion.\(name).timingFunction") }
            return MotionToken(name: name, milliseconds: milliseconds, timing: curve)
        }
        // 手机的字号档与 Mac 的一档对一档:缺了哪档、多了哪档都报出来
        let macNames = typography.map(\.name), mobileNames = mobileTypography.map(\.name)
        if let missing = macNames.first(where: { !mobileNames.contains($0) }) {
            throw Unsupported(key: "typography.\(Self.mobilePrefix)\(missing)")
        }
        if let extra = mobileTypography.first(where: { !macNames.contains($0.name) }) { throw Unsupported(key: extra.key) }
        // 各组之内转成代码里的名字后不能撞(`a-b` 与 `a--b` 都转成 `aB`)
        let colorGroups = Dictionary(grouping: allColors, by: \.group).values
        for names in colorGroups.map({ $0.map { ($0.name, $0.key) } })
            + [radius, spacing].map({ $0.map { ($0.name, $0.key) } })
            + [typography, mobileTypography].map({ $0.map { ($0.name, $0.key) } })
            + [motion.map { ($0.name, "motion.\($0.name)") }] {
            try Self.checkUnique(names)
        }
        // 组名本身也按转名后的名字查重:两个组在生成文件里是同名的外层类型(`a-b` 与 `a--b` 都是 `AB`)
        try Self.checkUnique(Dictionary(grouping: allColors, by: \.group).keys.compactMap { $0 }.map { ($0, "colors.\($0)") })
    }

    typealias Unsupported = DesignTokensGenerator.Unsupported

    /// 令牌名与组名只许小写字母、数字、连字符,字母打头——两种语言转出来的名字才都合法
    private static func checkName(_ name: String, key: String) throws {
        guard name.range(of: "^[a-z][a-z0-9-]*$", options: .regularExpression) != nil else { throw Unsupported(key: key) }
    }

    /// 一组名字转成代码名后不得重名;Kotlin 把顶层颜色与 mobile 组合并到一处之后也调它查重
    static func checkUnique(_ names: [(name: String, key: String)]) throws {
        var seen = Set<String>()
        for (name, key) in names where !seen.insert(DesignTokensGenerator.camelCase(name)).inserted { throw Unsupported(key: key) }
    }

    /// 数值要是有穷的非负数,上限 10000(与动效时长同一上限,现有的最大令牌 rounded.full 才 9999):
    /// nan、无穷、负数要么生成坏代码(`nanf`、负字号),要么让整型转换崩,都在这里报出来
    private static func checkNumber(_ value: Double, key: String) throws {
        guard value.isFinite, (0...10_000).contains(value) else { throw Unsupported(key: key) }
    }

    private static func colors(_ doc: DesignDoc) throws -> [ColorToken] {
        try doc.entries.filter { $0.key.hasPrefix("colors.") }.map { entry in
            let path = entry.key.split(separator: ".").dropFirst().map(String.init)
            for part in path { try checkName(part, key: entry.key) }
            // `mobile` 与 `mac` 只认作组名;顶层的 `mobile-…`、`mac-…` 颜色读不出是不是只给一端,不收
            guard (1...2).contains(path.count), path.count == 2 || !isPlatformMarked(path[0]),
                  let color = doc.color(entry.key),
                  [color.red, color.green, color.blue].allSatisfy((0...255).contains), (0...1).contains(color.opacity)
            else { throw Unsupported(key: entry.key) }
            return ColorToken(key: entry.key, raw: entry.value, group: path.count == 2 ? path[0] : nil, name: path.last!, color: color)
        }
    }

    private static func lengths(_ doc: DesignDoc, group: String) throws -> [LengthToken] {
        try doc.entries.filter { $0.key.hasPrefix("\(group).") }.map { entry in
            let parts = entry.key.split(separator: ".").map(String.init)
            guard parts.count == 2, let value = doc.number(entry.key) else { throw Unsupported(key: entry.key) }
            try checkName(parts[1], key: entry.key)
            try checkNumber(value, key: entry.key)
            // 圆角与间距两端同值,还没有只给一端的档
            guard !isPlatformMarked(parts[1]) else { throw Unsupported(key: entry.key) }
            return LengthToken(key: entry.key, raw: entry.value, name: parts[1], value: value)
        }
    }

    private static func fonts(_ doc: DesignDoc) throws -> [FontToken] {
        try records(doc, group: "typography").map { name, fields in
            guard let size = fields["fontSize"].flatMap({ Double($0.replacingOccurrences(of: "px", with: "")) }),
                  let weight = fields["fontWeight"].flatMap(Int.init) else { throw Unsupported(key: "typography.\(name)") }
            guard (1...9).contains(weight / 100), weight % 100 == 0 else { throw Unsupported(key: "typography.\(name).fontWeight") }
            try checkNumber(size, key: "typography.\(name).fontSize")
            let tier = name.hasPrefix(mobilePrefix) ? String(name.dropFirst(mobilePrefix.count)) : name
            try checkName(tier, key: "typography.\(name)")
            return FontToken(key: "typography.\(name)", name: tier, family: fields["fontFamily"] ?? "", size: size, weight: weight)
        }
    }

    /// 两层的组(`typography.body.fontSize`)按第二层收成一条条记录,保留先后顺序
    private static func records(_ doc: DesignDoc, group: String) throws -> [(name: String, fields: [String: String])] {
        var names: [String] = []
        var fields: [String: [String: String]] = [:]
        for entry in doc.entries where entry.key.hasPrefix("\(group).") {
            let parts = entry.key.split(separator: ".").map(String.init)
            guard parts.count == 3 else { throw Unsupported(key: entry.key) }
            try checkName(parts[1], key: entry.key)
            if group != "typography", isPlatformMarked(parts[1]) { throw Unsupported(key: entry.key) }
            if fields[parts[1]] == nil { names.append(parts[1]) }
            fields[parts[1], default: [:]][parts[2]] = entry.value
        }
        return names.map { ($0, fields[$0] ?? [:]) }
    }
}

/// 把 `DESIGN.md` 文件头的令牌渲染成 `Sources/StatusSurface/DesignTokens.swift`(ADR-0029 第 3 节的映射)。
/// 组名与顶层键一一对应;嵌套的组拼成嵌套的枚举(`colors.glass.shade-top` → `Colors.Glass.shadeTop`)。
/// `components` 不生成——它是文档里的组合说明,没有独立的数值;只给手机的令牌(`colors.mobile.*`、`typography.mobile-*`)也不生成。
/// Kotlin 那份见 `DesignTokensKotlinGenerator`
enum DesignTokensGenerator {
    struct Unsupported: Error, CustomStringConvertible {
        let key: String
        var description: String { "生成器不认识 `\(key)` 这种写法:先改 Tests/VelaTests/DesignTokensGenerator.swift" }
    }

    static func render(_ doc: DesignDoc) throws -> String {
        let tokens = try DesignTokenSet(doc)
        var lines: [String] = [
            "// 由 DESIGN.md 文件头的令牌生成,不要手改(ADR-0029)。",
            "// 改了 DESIGN.md 的数值后重新生成:VELA_WRITE_DESIGN_TOKENS=1 swift test --filter DesignTokensTests",
            "",
            "import SwiftUI",
            "",
            "/// `DESIGN.md` 里的设计令牌。组名与文档的顶层键一一对应,名字由令牌名机械转来(`shade-top` → `shadeTop`);",
            "/// 每个常量上面一行是它在文档里的路径与原值。阴影、按下时的不透明度、细边的宽度只写在文档的正文里,不在这里。",
            "/// 单位按 Web 的写法,在 Vela 里 1px 就是 1pt",
            "public enum DesignTokens {",
        ]
        lines += colors(tokens.colors + tokens.macColors)
        lines += lengths(tokens.radius, enumName: "Radius")
        lines += lengths(tokens.spacing, enumName: "Spacing")
        lines += typography(tokens.typography)
        lines += motion(tokens.motion)
        lines += ["}", ""]
        return lines.joined(separator: "\n")
    }

    // MARK: - 各组

    private static func colors(_ tokens: [DesignTokenSet.ColorToken]) -> [String] {
        var lines = ["    public enum Colors {"]
        var openGroup: String?
        func closeGroup() {
            if openGroup != nil { lines += ["        }", ""] }
            openGroup = nil
        }
        for token in tokens {
            let indent: String
            if let group = token.group {
                if openGroup != group {
                    closeGroup()
                    lines.append("        public enum \(typeCase(group)) {")
                    openGroup = group
                }
                indent = "            "
            } else {
                closeGroup()
                indent = "        "
            }
            let name = swiftName(token.name)
            let color = token.color
            lines.append("\(indent)/// \(token.key) · \(token.raw)")
            lines.append("\(indent)public static let \(name) = Color(.sRGB, red: \(color.red) / 255, green: \(color.green) / 255,"
                + " blue: \(color.blue) / 255, opacity: \(color.opacity))")
            lines.append("")
        }
        closeGroup()
        if lines.count > 1 { lines.removeLast() }
        lines.append("    }")
        lines.append("")
        return lines
    }

    private static func lengths(_ tokens: [DesignTokenSet.LengthToken], enumName: String) -> [String] {
        var lines = ["    public enum \(enumName) {"]
        for token in tokens {
            lines.append("        /// \(token.key) · \(token.raw)")
            lines.append("        public static let \(swiftName(token.name)): CGFloat = \(shown(token.value))")
        }
        lines.append("    }")
        lines.append("")
        return lines
    }

    private static func typography(_ tokens: [DesignTokenSet.FontToken]) -> [String] {
        var lines = ["    public enum Typography {"]
        for token in tokens {
            var call = "Font.system(size: \(shown(token.size)), weight: .\(weightName(token.weight))"
            if token.monospaced { call += ", design: .monospaced" }
            call += ")"
            lines.append("        /// typography.\(token.name) · \(token.family) \(shown(token.size))px \(token.weight)")
            lines.append("        public static let \(swiftName(token.name)) = \(call)")
            lines.append("        /// typography.\(token.name) 的字号(pt):给吃数字、拿不到 Font 的地方用(如 markdown 主题)")
            lines.append("        public static let \(swiftName(token.name))Size: CGFloat = \(shown(token.size))")
            lines.append("")
        }
        if lines.count > 1 { lines.removeLast() }
        lines.append("    }")
        lines.append("")
        return lines
    }

    private static func motion(_ tokens: [DesignTokenSet.MotionToken]) -> [String] {
        var lines = ["    public enum Motion {"]
        for token in tokens {
            let seconds = shown(Double(token.milliseconds) / 1000)
            lines.append("        /// motion.\(token.name) · \(token.milliseconds)ms \(token.timing.css)")
            lines.append("        public static let \(swiftName(token.name)) = Animation.\(animation(token.timing, seconds: seconds))")
            lines.append("        /// motion.\(token.name) 的时长(秒):给 AppKit 那边自己起动画的地方用")
            lines.append("        public static let \(swiftName(token.name))Duration: TimeInterval = \(seconds)")
            if case .bezier(let points) = token.timing {
                lines.append("        /// motion.\(token.name) 的曲线:给自己一拍拍推进的地方用")
                lines.append("        public static let \(swiftName(token.name))Curve = UnitCurve.bezier("
                    + "startControlPoint: UnitPoint(x: \(shown(points[0])), y: \(shown(points[1]))),"
                    + " endControlPoint: UnitPoint(x: \(shown(points[2])), y: \(shown(points[3]))))")
            }
            lines.append("")
        }
        if lines.count > 1 { lines.removeLast() }
        lines.append("    }")
        return lines
    }

    /// CSS 的缓动对应到 SwiftUI 的曲线
    private static func animation(_ timing: DesignTokenSet.Timing, seconds: String) -> String {
        switch timing {
        case .easeInOut: "easeInOut(duration: \(seconds))"
        case .easeOut: "easeOut(duration: \(seconds))"
        case .easeIn: "easeIn(duration: \(seconds))"
        case .linear: "linear(duration: \(seconds))"
        case .bezier(let points):
            "timingCurve(\(points.map(shown).joined(separator: ", ")), duration: \(seconds))"
        }
    }

    // MARK: - 名字与数值的写法

    /// 令牌名转成 Swift 名字:`shade-top` → `shadeTop`;组名转成类型名:`glass` → `Glass`。
    /// Swift 的保留字不能直接当名字,转出来撞上的加反引号
    private static let keywords: Set<String> = [
        "as", "break", "case", "catch", "class", "continue", "default", "defer", "do", "else", "enum", "extension",
        "false", "for", "func", "guard", "if", "import", "in", "init", "internal", "is", "let", "nil", "operator",
        "private", "protocol", "public", "repeat", "return", "self", "static", "struct", "super", "switch", "throw",
        "throws", "true", "try", "typealias", "var", "where", "while",
    ]

    static func swiftName(_ token: String) -> String {
        let name = camelCase(token)
        return keywords.contains(name) ? "`\(name)`" : name
    }

    /// `shade-top` → `shadeTop`;两种语言的名字都由它转来,保证两端同名
    static func camelCase(_ token: String) -> String {
        var parts = token.split(separator: "-").map(String.init)
        for index in parts.indices.dropFirst() { parts[index] = parts[index].prefix(1).uppercased() + parts[index].dropFirst() }
        return parts.joined()
    }

    static func typeCase(_ token: String) -> String {
        let name = camelCase(token)
        return name.prefix(1).uppercased() + name.dropFirst()
    }

    private static func weightName(_ weight: Int) -> String {
        let names = [100: "ultraLight", 200: "thin", 300: "light", 400: "regular", 500: "medium",
                     600: "semibold", 700: "bold", 800: "heavy", 900: "black"]
        return names[weight]!
    }

    /// 数字写成 Swift 字面量:整数不带小数点,其余原样
    private static func shown(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(value)
    }
}
