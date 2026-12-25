package com.gaozimeng.vela.android.ui.markdown

import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextLinkStyles
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.withLink
import androidx.compose.ui.text.withStyle
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import org.commonmark.ext.gfm.strikethrough.Strikethrough
import org.commonmark.node.Code
import org.commonmark.node.Emphasis
import org.commonmark.node.HardLineBreak
import org.commonmark.node.HtmlInline
import org.commonmark.node.Image
import org.commonmark.node.Link
import org.commonmark.node.Node
import org.commonmark.node.SoftLineBreak
import org.commonmark.node.StrongEmphasis
import org.commonmark.node.Text

/**
 * 行内:粗体、斜体、删除线、行内代码、链接与裸网址;软换行当空格。图片不加载(DESIGN.md「Do's and Don'ts」)。
 * 链接用 Compose 的 [LinkAnnotation.Url]:点了交给系统浏览器,哪些地址算链接见 [webLink]。
 */
fun inlineText(node: Node): AnnotatedString = buildAnnotatedString { appendChildren(node, linkify = true) }

/** [linkify] 为假:已经在一个链接的字面里,里面的网址不再单独成链接 */
private fun AnnotatedString.Builder.appendChildren(
    node: Node,
    linkify: Boolean,
) {
    // 解析器会把一段字在下划线之类的地方切开:挨着的几段拼回去再找网址
    val plain = StringBuilder()
    var child = node.firstChild
    while (child != null) {
        if (child is Text) {
            plain.append(child.literal.withoutDirectionControls())
        } else {
            appendPlain(plain.toString(), linkify)
            plain.clear()
            appendNode(child, linkify)
        }
        child = child.next
    }
    appendPlain(plain.toString(), linkify)
}

private fun AnnotatedString.Builder.appendNode(
    node: Node,
    linkify: Boolean,
) {
    when (node) {
        is SoftLineBreak -> append(' ')
        is HardLineBreak -> append('\n')
        is StrongEmphasis -> withStyle(SpanStyle(fontWeight = FontWeight.Bold)) { appendChildren(node, linkify) }
        is Emphasis -> withStyle(SpanStyle(fontStyle = FontStyle.Italic)) { appendChildren(node, linkify) }
        is Strikethrough -> withStyle(SpanStyle(textDecoration = TextDecoration.LineThrough)) { appendChildren(node, linkify) }
        is Code -> withStyle(CodeSpan) { append(node.literal) }
        is Link -> appendLink(node)
        // 不渲染 HTML,但字不能丢(没加反引号的 List<String> 会被当成标签);<br> 是表格里换行的写法
        is HtmlInline -> append(if (LineBreakTag.matches(node.literal)) "\n" else node.literal)
        is Image -> Unit
        else -> appendChildren(node, linkify)
    }
}

private fun AnnotatedString.Builder.appendPlain(
    text: String,
    linkify: Boolean,
) {
    var done = 0
    for (range in if (linkify) bareUrls(text) else emptyList()) {
        val link = webLink(text.substring(range)) ?: continue
        append(text.substring(done, range.first))
        withLink(annotation(link)) { append(text.substring(range)) }
        if (link.disguised) appendHost(link)
        done = range.last + 1
    }
    append(text.substring(done))
}

private fun AnnotatedString.Builder.appendLink(node: Link) {
    val link = webLink(node.destination)
    // 字面里的方向控制符能把后面的主机名倒着排,去掉
    val label = buildAnnotatedString { appendChildren(node, linkify = false) }.withoutFormatCharacters()
    if (link == null) {
        append(label)
        return
    }
    withLink(annotation(link)) { append(label) }
    if (!link.isSpelledBy(label.text)) appendHost(link)
}

private fun AnnotatedString.withoutFormatCharacters(): AnnotatedString =
    if (text.none { it.category == CharCategory.FORMAT }) this else AnnotatedString(text.filter { it.category != CharCategory.FORMAT })

private fun AnnotatedString.Builder.appendHost(link: WebLink) {
    withStyle(SpanStyle(color = VelaColors.textSecondary)) { append(" (${link.host})") }
}

/** 链接与正文同色、加下划线(DESIGN.md「字不染色」里回复里的链接) */
private fun annotation(link: WebLink) =
    LinkAnnotation.Url(link.url, TextLinkStyles(SpanStyle(color = VelaColors.primary, textDecoration = TextDecoration.Underline)))

private val CodeSpan =
    SpanStyle(fontFamily = VelaType.mono.fontFamily, fontSize = VelaType.mono.fontSize, background = VelaColors.fillHover)

private val LineBreakTag = Regex("""<br\s*/?>""", RegexOption.IGNORE_CASE)
