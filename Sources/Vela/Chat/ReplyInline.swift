import AppKit
import MarkdownUI
import StatusSurface
import SwiftUI

/// 回复里带行内代码或链接的一段字:代码有圆角的底,链接是蓝的、常用网站前面有它的图标。
/// markdown 库的行内只能给直角的底、放不了图标,所以这样的段落自己拼一段 `Text`;别的段落照旧用库画好的那份(`plain`)
struct ReplyInline<Plain: View>: View {
    let plain: Plain
    /// 这一段的 markdown 原文
    let markdown: String
    var size = DesignTokens.Typography.bodySize
    var weight = NSFont.Weight.regular
    /// 系统开了「不以颜色区分」:链接补上下划线
    @Environment(\.accessibilityDifferentiateWithoutColor) private var underlinesLinks

    var body: some View {
        if ReplyPieces.needed(markdown) {
            ReplyPieces.text(ReplyPieces.of(markdown, style: .init(size: size, weight: weight, underlinesLinks: underlinesLinks)))
                .backgroundPreferenceValue(Text.LayoutKey.self) { InlineCodeGround(layouts: $0) }
        } else {
            plain
        }
    }
}

/// 一段回复拆成的几截:普通的字、行内代码、链接
enum ReplyPieces {
    struct Piece {
        var text: AttributedString
        var isCode = false
        /// 链接的头一截才有
        var icon: SiteIcon?
    }

    /// 走到这一截时外层给的样子
    struct Style {
        var size: CGFloat
        var weight: NSFont.Weight
        var underlinesLinks = false
        var isItalic = false
        var isStruck = false
        var link: URL?

        var attributes: AttributeContainer { attributes(font: Font(NSFont.systemFont(ofSize: size, weight: weight) as CTFont)) }

        /// 等宽字在正文里显大,按两档字号的比例收一点;标题里跟着标题放大
        var codeAttributes: AttributeContainer {
            let scale = DesignTokens.Typography.monoSize / DesignTokens.Typography.bodySize
            return attributes(font: Font(NSFont.monospacedSystemFont(ofSize: size * scale, weight: weight) as CTFont))
        }

        private func attributes(font: Font) -> AttributeContainer {
            var container = AttributeContainer()
            container.font = isItalic ? font.italic() : font
            if isStruck { container.strikethroughStyle = .single }
            if let link {
                container.link = link
                container.foregroundColor = SurfaceColors.Ink.blue
                if underlinesLinks { container.underlineStyle = .single }
            }
            return container
        }
    }

    /// 有没有要自己画的东西;宁可多认,多认的自己拼出来也是同一个样子
    static func needed(_ markdown: String) -> Bool {
        markdown.contains("`") || markdown.contains("](") || markdown.contains("<")
    }

    static func of(_ markdown: String, style: Style) -> [Piece] {
        MarkdownTree.read(markdown) { document in
            document.children.flatMap(\.children).flatMap { pieces($0, style) }
        } ?? []
    }

    private static func pieces(_ node: Node, _ style: Style) -> [Piece] {
        func inside(_ change: (inout Style) -> Void) -> [Piece] {
            var inner = style
            change(&inner)
            return node.children.flatMap { pieces($0, inner) }
        }
        func plain(_ string: String) -> [Piece] { [Piece(text: AttributedString(string, attributes: style.attributes))] }

        switch node.type {
        case "text": return plain(node.literal ?? "")
        case "softbreak": return plain(" ")
        case "linebreak": return plain("\n")
        case "html_inline":
            let html = node.literal ?? ""
            return plain(html.lowercased().hasPrefix("<br") ? "\n" : html)
        case "code": return [Piece(text: AttributedString(node.literal ?? "", attributes: style.codeAttributes), isCode: true)]
        case "emph": return inside { $0.isItalic = true }
        case "strong": return inside { $0.weight = .semibold }
        case "strikethrough": return inside { $0.isStruck = true }
        case "link":
            let url = URL(string: node.url ?? "")
            var linked = inside { $0.link = url }
            if !linked.isEmpty { linked[0].icon = SiteIcon.of(url) }
            return linked
        default: return [] // 图片不加载
        }
    }

    @MainActor static func text(_ pieces: [Piece]) -> Text {
        var line = LocalizedStringKey.StringInterpolation(literalCapacity: 0, interpolationCount: pieces.count * 2)
        for (index, piece) in pieces.enumerated() {
            if let icon = piece.icon {
                // 图标后面接一个看不见的连字符,换行时不与链接的字分开
                line.appendInterpolation(Text(Image(nsImage: icon.image)).foregroundStyle(SurfaceColors.Ink.blue).baselineOffset(-1.5))
                line.appendInterpolation(Text(verbatim: "\u{2060}"))
            }
            // 代码的底比字宽一圈:挨着它的两边各让开一点。不加空格,选字复制出去才是原文
            let next = index + 1 < pieces.count ? pieces[index + 1] : nil
            guard let last = piece.text.characters.indices.last, piece.isCode || (next?.isCode == true && next?.icon == nil) else {
                line.appendInterpolation(Text(piece.text))
                continue
            }
            let hasSpace = piece.isCode ? next?.text.characters.first?.isWhitespace == true : piece.text.characters[last].isWhitespace
            let gap = hasSpace ? InlineCodeGround.outset : InlineCodeGround.outset + 2
            var end = AttributedString(piece.text[last...])
            end.kern = gap
            let (head, tail) = (Text(AttributedString(piece.text[..<last])), Text(end))
            line.appendInterpolation(piece.isCode ? head.customAttribute(InlineCodeMark(trailing: 0)) : head)
            line.appendInterpolation(piece.isCode ? tail.customAttribute(InlineCodeMark(trailing: gap)) : tail)
        }
        return Text(LocalizedStringKey(stringInterpolation: line))
    }
}

/// 记在行内代码那几截字上,画底时按它找
private struct InlineCodeMark: TextAttribute {
    /// 这一截末尾让出来的空:排字把它算在字宽里,画底时要减掉
    let trailing: CGFloat
}

/// 行内代码的底:按排好的字的位置画在字后面,折行的一行一块。字还是系统的那段,选字、点链接都照常
private struct InlineCodeGround: View {
    let layouts: Text.LayoutKey.Value
    /// 底比字左右各宽多少
    static let outset: CGFloat = 3

    var body: some View {
        GeometryReader { proxy in
            Path { path in
                for item in layouts {
                    let origin = proxy[item.origin]
                    for rect in item.layout.flatMap(Self.grounds) {
                        path.addRoundedRect(in: rect.offsetBy(dx: origin.x, dy: origin.y),
                                            cornerSize: CGSize(width: DesignTokens.Radius.xs, height: DesignTokens.Radius.xs), style: .continuous)
                    }
                }
            }
            .fill(SurfaceColors.fillHover) // 与代码块同一档底
        }
    }

    /// 一行里挨着的代码连成一块
    private static func grounds(in line: Text.Layout.Line) -> [CGRect] {
        var found: [CGRect] = []
        var isOpen = false
        for run in line {
            guard let mark = run[InlineCodeMark.self] else { isOpen = false; continue }
            var bounds = run.typographicBounds.rect
            bounds.size.width -= mark.trailing
            if isOpen, let last = found.last { found[found.count - 1] = last.union(bounds) } else { found.append(bounds) }
            isOpen = true
        }
        return found.map { $0.insetBy(dx: -outset, dy: -1) }
    }
}
