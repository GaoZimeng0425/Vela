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
    func color(_ key: String) -> Color? {
        guard let value = self[key] else { return nil }
        if value.hasPrefix("#"), value.count == 7, let number = UInt32(value.dropFirst(), radix: 16) {
            return Color(red: Int(number >> 16 & 0xFF), green: Int(number >> 8 & 0xFF), blue: Int(number & 0xFF), opacity: 1)
        }
        let parts = value.trimmingCharacters(in: CharacterSet(charactersIn: "rgba()"))
            .split(separator: ",").map { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 4, let red = parts[0], let green = parts[1], let blue = parts[2], let alpha = parts[3] else { return nil }
        return Color(red: Int(red.rounded()), green: Int(green.rounded()), blue: Int(blue.rounded()), opacity: alpha)
    }

    /// 长度令牌(去掉 px)与不带单位的数字;认不出的是 nil
    func number(_ key: String) -> Double? {
        Double(self[key]?.replacingOccurrences(of: "px", with: "") ?? "")
    }
}

/// 文件头的令牌按组解析、校验好的样子(ADR-0029 第 3 节的映射,ADR-0036 第 3.8 节加了 Kotlin 一份)。
/// Swift 与 Kotlin 两份生成文件都从这里取:写法认不认得只在这里判一次,两份不会一份收一份拒。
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
        let name: String
        let family: String
        let size: Double
        /// 100–900,整百
        let weight: Int
        var monospaced: Bool { family.lowercased().contains("mono") }
    }

    /// CSS 的缓动名;两端各自对应到自己的曲线
    enum Timing: String {
        case easeInOut = "ease-in-out", easeOut = "ease-out", easeIn = "ease-in", linear
    }

    struct MotionToken {
        let name: String
        let milliseconds: Double
        let timing: Timing
    }

    let colors: [ColorToken]
    let radius: [LengthToken]
    let spacing: [LengthToken]
    let typography: [FontToken]
    let motion: [MotionToken]

    init(_ doc: DesignDoc) throws {
        colors = try Self.colors(doc)
        radius = try Self.lengths(doc, group: "rounded")
        spacing = try Self.lengths(doc, group: "spacing")
        typography = try Self.records(doc, group: "typography").map { name, fields in
            guard let size = fields["fontSize"].flatMap({ Double($0.replacingOccurrences(of: "px", with: "")) }),
                  let weight = fields["fontWeight"].flatMap(Int.init) else { throw Unsupported(key: "typography.\(name)") }
            guard (1...9).contains(weight / 100), weight % 100 == 0 else { throw Unsupported(key: "typography.\(name).fontWeight") }
            return FontToken(name: name, family: fields["fontFamily"] ?? "", size: size, weight: weight)
        }
        motion = try Self.records(doc, group: "motion").map { name, fields in
            guard let milliseconds = fields["duration"].flatMap({ Double($0.replacingOccurrences(of: "ms", with: "")) }),
                  let timing = fields["timingFunction"] else { throw Unsupported(key: "motion.\(name)") }
            guard let curve = Timing(rawValue: timing) else { throw Unsupported(key: "motion.\(name).timingFunction") }
            return MotionToken(name: name, milliseconds: milliseconds, timing: curve)
        }
    }

    typealias Unsupported = DesignTokensGenerator.Unsupported

    private static func colors(_ doc: DesignDoc) throws -> [ColorToken] {
        try doc.entries.filter { $0.key.hasPrefix("colors.") }.map { entry in
            let path = entry.key.split(separator: ".").dropFirst().map(String.init)
            guard (1...2).contains(path.count), let color = doc.color(entry.key),
                  [color.red, color.green, color.blue].allSatisfy((0...255).contains), (0...1).contains(color.opacity)
            else { throw Unsupported(key: entry.key) }
            return ColorToken(key: entry.key, raw: entry.value, group: path.count == 2 ? path[0] : nil, name: path.last!, color: color)
        }
    }

    private static func lengths(_ doc: DesignDoc, group: String) throws -> [LengthToken] {
        try doc.entries.filter { $0.key.hasPrefix("\(group).") }.map { entry in
            let parts = entry.key.split(separator: ".").map(String.init)
            guard parts.count == 2, let value = doc.number(entry.key) else { throw Unsupported(key: entry.key) }
            return LengthToken(key: entry.key, raw: entry.value, name: parts[1], value: value)
        }
    }

    /// 两层的组(`typography.body.fontSize`)按第二层收成一条条记录,保留先后顺序
    private static func records(_ doc: DesignDoc, group: String) throws -> [(name: String, fields: [String: String])] {
        var names: [String] = []
        var fields: [String: [String: String]] = [:]
        for entry in doc.entries where entry.key.hasPrefix("\(group).") {
            let parts = entry.key.split(separator: ".").map(String.init)
            guard parts.count == 3 else { throw Unsupported(key: entry.key) }
            if fields[parts[1]] == nil { names.append(parts[1]) }
            fields[parts[1], default: [:]][parts[2]] = entry.value
        }
        return names.map { ($0, fields[$0] ?? [:]) }
    }
}

/// 把 `DESIGN.md` 文件头的令牌渲染成 `Sources/StatusSurface/DesignTokens.swift`(ADR-0029 第 3 节的映射)。
/// 组名与顶层键一一对应;嵌套的组拼成嵌套的枚举(`colors.glass.shade-top` → `Colors.Glass.shadeTop`)。
/// `components` 不生成——它是文档里的组合说明,没有独立的数值。Kotlin 那份见 `DesignTokensKotlinGenerator`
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
        lines += try colors(tokens.colors)
        lines += lengths(tokens.radius, enumName: "Radius")
        lines += lengths(tokens.spacing, enumName: "Spacing")
        lines += typography(tokens.typography)
        lines += motion(tokens.motion)
        lines += ["}", ""]
        return lines.joined(separator: "\n")
    }

    // MARK: - 各组

    private static func colors(_ tokens: [DesignTokenSet.ColorToken]) throws -> [String] {
        var lines = ["    public enum Colors {"]
        var openGroup: String?
        var seen = Set<String>()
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
            guard seen.insert(name).inserted else { throw Unsupported(key: token.key) }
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
        // CSS 的缓动名对应到 SwiftUI 的曲线
        let curves: [DesignTokenSet.Timing: String] = [.easeInOut: "easeInOut", .easeOut: "easeOut", .easeIn: "easeIn", .linear: "linear"]
        var lines = ["    public enum Motion {"]
        for token in tokens {
            let seconds = shown(token.milliseconds / 1000)
            lines.append("        /// motion.\(token.name) · \(shown(token.milliseconds))ms \(token.timing.rawValue)")
            lines.append("        public static let \(swiftName(token.name)) = Animation.\(curves[token.timing]!)(duration: \(seconds))")
            lines.append("        /// motion.\(token.name) 的时长(秒):给 AppKit 那边自己起动画的地方用")
            lines.append("        public static let \(swiftName(token.name))Duration: TimeInterval = \(seconds)")
            lines.append("")
        }
        if lines.count > 1 { lines.removeLast() }
        lines.append("    }")
        return lines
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
