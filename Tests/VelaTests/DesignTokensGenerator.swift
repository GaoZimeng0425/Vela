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

/// 把 `DESIGN.md` 文件头的令牌渲染成 `Sources/StatusSurface/DesignTokens.swift`(ADR-0029 第 3 节的映射)。
/// 组名与顶层键一一对应;嵌套的组拼成嵌套的枚举(`colors.glass.shade-top` → `Colors.Glass.shadeTop`)。
/// `components` 不生成——它是文档里的组合说明,没有独立的数值
enum DesignTokensGenerator {
    struct Unsupported: Error, CustomStringConvertible {
        let key: String
        var description: String { "生成器不认识 `\(key)` 这种写法:先改 Tests/VelaTests/DesignTokensGenerator.swift" }
    }

    static func render(_ doc: DesignDoc) throws -> String {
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
        lines += try colors(doc)
        lines += try lengths(doc, group: "rounded", enumName: "Radius")
        lines += try lengths(doc, group: "spacing", enumName: "Spacing")
        lines += try typography(doc)
        lines += try motion(doc)
        lines += ["}", ""]
        return lines.joined(separator: "\n")
    }

    // MARK: - 各组

    private static func colors(_ doc: DesignDoc) throws -> [String] {
        var lines = ["    public enum Colors {"]
        var openGroup: String?
        var seen = Set<String>()
        func closeGroup() {
            if openGroup != nil { lines += ["        }", ""] }
            openGroup = nil
        }
        for entry in doc.entries where entry.key.hasPrefix("colors.") {
            let path = entry.key.split(separator: ".").dropFirst().map(String.init)
            guard let color = doc.color(entry.key) else { throw Unsupported(key: entry.key) }
            let indent: String
            switch path.count {
            case 1:
                closeGroup()
                indent = "        "
            case 2:
                if openGroup != path[0] {
                    closeGroup()
                    lines.append("        public enum \(typeCase(path[0])) {")
                    openGroup = path[0]
                }
                indent = "            "
            default:
                throw Unsupported(key: entry.key)
            }
            let name = swiftName(path.last!)
            guard seen.insert(name).inserted else { throw Unsupported(key: entry.key) }
            lines.append("\(indent)/// \(entry.key) · \(entry.value)")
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

    private static func lengths(_ doc: DesignDoc, group: String, enumName: String) throws -> [String] {
        var lines = ["    public enum \(enumName) {"]
        for entry in doc.entries where entry.key.hasPrefix("\(group).") {
            guard entry.key.split(separator: ".").count == 2, let value = doc.number(entry.key) else { throw Unsupported(key: entry.key) }
            lines.append("        /// \(entry.key) · \(entry.value)")
            lines.append("        public static let \(swiftName(String(entry.key.split(separator: ".").last!))): CGFloat = \(shown(value))")
        }
        lines.append("    }")
        lines.append("")
        return lines
    }

    private static func typography(_ doc: DesignDoc) throws -> [String] {
        var names: [String] = []
        var fields: [String: [String: String]] = [:]
        for entry in doc.entries where entry.key.hasPrefix("typography.") {
            let parts = entry.key.split(separator: ".").map(String.init)
            guard parts.count == 3 else { throw Unsupported(key: entry.key) }
            if fields[parts[1]] == nil { names.append(parts[1]) }
            fields[parts[1], default: [:]][parts[2]] = entry.value
        }
        var lines = ["    public enum Typography {"]
        for name in names {
            guard let size = fields[name]?["fontSize"].flatMap({ Double($0.replacingOccurrences(of: "px", with: "")) }),
                  let weight = fields[name]?["fontWeight"].flatMap(Double.init) else { throw Unsupported(key: "typography.\(name)") }
            let family = fields[name]?["fontFamily"] ?? ""
            var call = "Font.system(size: \(shown(size)), weight: .\(try weightName(weight, key: "typography.\(name)"))"
            if family.lowercased().contains("mono") { call += ", design: .monospaced" }
            call += ")"
            lines.append("        /// typography.\(name) · \(family) \(shown(size))px \(shown(weight))")
            lines.append("        public static let \(swiftName(name)) = \(call)")
            lines.append("        /// typography.\(name) 的字号(pt):给吃数字、拿不到 Font 的地方用(如 markdown 主题)")
            lines.append("        public static let \(swiftName(name))Size: CGFloat = \(shown(size))")
            lines.append("")
        }
        lines.removeLast()
        lines.append("    }")
        lines.append("")
        return lines
    }

    private static func motion(_ doc: DesignDoc) throws -> [String] {
        var names: [String] = []
        var fields: [String: [String: String]] = [:]
        for entry in doc.entries where entry.key.hasPrefix("motion.") {
            let parts = entry.key.split(separator: ".").map(String.init)
            guard parts.count == 3 else { throw Unsupported(key: entry.key) }
            if fields[parts[1]] == nil { names.append(parts[1]) }
            fields[parts[1], default: [:]][parts[2]] = entry.value
        }
        var lines = ["    public enum Motion {"]
        for name in names {
            guard let milliseconds = fields[name]?["duration"].flatMap({ Double($0.replacingOccurrences(of: "ms", with: "")) }),
                  let timing = fields[name]?["timingFunction"] else { throw Unsupported(key: "motion.\(name)") }
            // CSS 的缓动名对应到 SwiftUI 的曲线
            let curves = ["ease-in-out": "easeInOut", "ease-out": "easeOut", "ease-in": "easeIn", "linear": "linear"]
            guard let curve = curves[timing] else { throw Unsupported(key: "motion.\(name).timingFunction") }
            let seconds = shown(milliseconds / 1000)
            lines.append("        /// motion.\(name) · \(shown(milliseconds))ms \(timing)")
            lines.append("        public static let \(swiftName(name)) = Animation.\(curve)(duration: \(seconds))")
            lines.append("        /// motion.\(name) 的时长(秒):给 AppKit 那边自己起动画的地方用")
            lines.append("        public static let \(swiftName(name))Duration: TimeInterval = \(seconds)")
            lines.append("")
        }
        lines.removeLast()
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
        var parts = token.split(separator: "-").map(String.init)
        for index in parts.indices.dropFirst() { parts[index] = parts[index].prefix(1).uppercased() + parts[index].dropFirst() }
        let name = parts.joined()
        return keywords.contains(name) ? "`\(name)`" : name
    }

    private static func typeCase(_ token: String) -> String {
        swiftName(token).prefix(1).uppercased() + swiftName(token).dropFirst()
    }

    private static func weightName(_ weight: Double, key: String) throws -> String {
        let names: [(Double, String)] = [
            (100, "ultraLight"), (200, "thin"), (300, "light"), (400, "regular"), (500, "medium"),
            (600, "semibold"), (700, "bold"), (800, "heavy"), (900, "black"),
        ]
        guard let name = names.first(where: { $0.0 == weight })?.1 else { throw Unsupported(key: "\(key).fontWeight") }
        return name
    }

    /// 数字写成 Swift 字面量:整数不带小数点,其余原样
    private static func shown(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(value)
    }
}
