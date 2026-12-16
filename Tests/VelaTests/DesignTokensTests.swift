import AppKit
import SwiftUI
import Testing
@testable import StatusSurface
@testable import Vela

/// `DESIGN.md` 里的令牌与 Swift 常量对齐(ADR-0027)。文档描述的是统一后的目标状态,两边对不上的只能列在待办清单里;
/// 清单只许变短:一项对齐了却还留着,测试会红;清单之外的对不上,也会红。
/// 代码里还是字面量、没有具名常量的数值(描边、白阶、叠色)这里比不了,收成常量后补进来
@MainActor
@Suite("设计令牌对齐", .timeLimit(.minutes(1)))
struct DesignTokensTests {
    /// 一个令牌对着的 Swift 常量:`actual` 取它的数值,`expected` 是文档里的。Swift 里的颜色常量只写了两位小数(0.70 乘 255 是 178.5,文档写 179),所以颜色容差 1;长度要分毫不差
    private struct Pair {
        let token: String
        let swift: String
        let actual: () -> Double
        let expected: Double
        let tolerance: Double

        var aligned: Bool { abs(actual() - expected) <= tolerance }
    }

    /// 还没对齐的,每项写明因为哪条决定没对齐。键是「令牌 ↔ Swift 常量」
    private let pending: [String: String] = [
        "rounded.xl ↔ GlassCard.radius": "ADR-0027 第 1 节第 3 条:状态浮窗改用同一个玻璃底,圆角从 22 收到 24",
        "rounded.window ↔ TaskPanelStyleMetrics.radius": "ADR-0027 第 1 节第 3 条:任务面板改用同一个玻璃底,圆角从 18 收到 30",
    ]

    private var pairs: [Pair] {
        var result: [Pair] = []
        func color(_ token: String, _ constant: Color, named swift: String) {
            let color = NSColor(constant).usingColorSpace(.sRGB)!
            for (channel, value) in [("red", color.redComponent), ("green", color.greenComponent), ("blue", color.blueComponent)] {
                result.append(Pair(token: "\(token) 的 \(channel)", swift: swift, actual: { Double(value) * 255 },
                                   expected: Double(DesignDoc.rgb(token)[channel] ?? -1), tolerance: 1))
            }
        }
        color("colors.amber", voiceAmber, named: "voiceAmber")
        color("colors.green", approveGreen, named: "approveGreen")
        color("colors.red", alertRed, named: "alertRed")
        func length(_ token: String, _ value: CGFloat, named swift: String) {
            result.append(Pair(token: token, swift: swift, actual: { Double(value) }, expected: DesignDoc.length(token), tolerance: 0))
        }
        length("rounded.window", ChatStyle.cardRadius, named: "ChatStyle.cardRadius")
        length("rounded.xl", ChatStyle.inputRadius, named: "ChatStyle.inputRadius")
        length("rounded.lg", ChatStyle.bubbleRadius, named: "ChatStyle.bubbleRadius")
        length("rounded.xl", GlassCard.radius, named: "GlassCard.radius")
        length("rounded.window", TaskPanelStyleMetrics.radius, named: "TaskPanelStyleMetrics.radius")
        length("typography.body.fontSize", ChatStyle.bodySize, named: "ChatStyle.bodySize")
        return result
    }

    @Test("文档读得出来:文件头的令牌在,颜色与长度都认得")
    func designDocIsReadable() {
        #expect(DesignDoc.tokens["colors.amber"] == "#FFB340")
        #expect(DesignDoc.rgb("colors.green") == ["red": 48, "green": 209, "blue": 89])
        #expect(DesignDoc.length("rounded.window") == 30)
        #expect(DesignDoc.length("typography.body.fontSize") == 13)
        // rgba 写法的分量本身就是 0–255
        #expect(DesignDoc.rgb("colors.text-secondary") == ["red": 255, "green": 255, "blue": 255])
        #expect(DesignDoc.rgb("colors.amber-tint") == ["red": 255, "green": 179, "blue": 64])
    }

    @Test("令牌与 Swift 常量相等;不相等的必须列在待办清单里,清单里的必须确实还没对齐")
    func tokensMatchSwiftConstants() {
        for pair in pairs {
            let key = "\(pair.token) ↔ \(pair.swift)"
            let aligned = pair.aligned
            if aligned {
                #expect(pending[key] == nil, "\(key) 已经对齐,从待办清单里删掉")
            } else {
                let expected = pair.expected < 0 ? "文档里没有这个令牌" : "文档 \(shown(pair.expected))"
                #expect(pending[key] != nil, "\(key) 对不上:\(expected),代码 \(shown(pair.actual()));没列进待办清单")
            }
        }
        // 清单里每一项都要有对应的比较,不然写着写着就成了没人查的注释
        let compared = Set(pairs.map { "\($0.token) ↔ \($0.swift)" })
        for key in pending.keys { #expect(compared.contains(key), "待办清单里的「\(key)」没有对应的比较") }
    }

    /// 失败文案里的数值:四舍五入到两位小数,整数不带 `.0`(颜色分量经 CGFloat 换算会带一串浮点尾数)
    private func shown(_ value: Double) -> String {
        let rounded = (value * 100).rounded() / 100
        return rounded == rounded.rounded() ? String(Int(rounded)) : String(rounded)
    }
}

/// 读 `DESIGN.md` 文件头的 YAML,拍平成「路径 → 原始字符串」。按缩进逐层拍平,几层都认;值只认引号里的
/// 颜色、长度与不带引号的数字。列表(`- 项`)会被静默忽略——这份文件不用列表,要加之前先改这里
private enum DesignDoc {
    static let tokens: [String: String] = {
        let url = URL(fileURLWithPath: #filePath)  // Tests/VelaTests/本文件 → 仓库根
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("DESIGN.md")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            Issue.record("读不到 \(url.path)")
            return [:]
        }
        return flatten(frontMatter(of: text))
    }()

    static func frontMatter(of text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let first = lines.firstIndex(of: "---"), let last = lines.dropFirst(first + 1).firstIndex(of: "---") else { return "" }
        return lines[(first + 1)..<last].joined(separator: "\n")
    }

    static func flatten(_ yaml: String) -> [String: String] {
        var stack: [(indent: Int, key: String)] = []
        var result: [String: String] = [:]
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
                result[(stack.map { $0.key } + [key]).joined(separator: ".")] = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            }
        }
        return result
    }

    /// 颜色令牌的 RGB(0–255):认 `#RRGGBB` 与 CSS 写法的 `rgba(r, g, b, a)`——分量本身就是 0–255,不再乘;
    /// 认不出的分量记成 -1,让它对不上、报出来,而不是悄悄当成 0
    static func rgb(_ token: String) -> [String: Int] {
        let value = tokens[token] ?? ""
        if value.hasPrefix("#"), let number = UInt32(value.dropFirst(), radix: 16) {
            return ["red": Int(number >> 16 & 0xFF), "green": Int(number >> 8 & 0xFF), "blue": Int(number & 0xFF)]
        }
        let parts = value.trimmingCharacters(in: CharacterSet(charactersIn: "rgba()"))
            .split(separator: ",").map { Double($0.trimmingCharacters(in: .whitespaces)) ?? -1 }
        guard parts.count >= 3 else { return [:] }
        return ["red": Int(parts[0].rounded()), "green": Int(parts[1].rounded()), "blue": Int(parts[2].rounded())]
    }

    /// 长度令牌(去掉 px)与不带单位的数字
    static func length(_ token: String) -> Double {
        Double(tokens[token]?.replacingOccurrences(of: "px", with: "") ?? "") ?? -1
    }
}
