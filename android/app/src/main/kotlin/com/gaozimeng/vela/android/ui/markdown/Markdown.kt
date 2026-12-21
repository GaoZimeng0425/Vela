package com.gaozimeng.vela.android.ui.markdown

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import org.commonmark.node.BlockQuote
import org.commonmark.node.BulletList
import org.commonmark.node.Code
import org.commonmark.node.Emphasis
import org.commonmark.node.FencedCodeBlock
import org.commonmark.node.HardLineBreak
import org.commonmark.node.Heading
import org.commonmark.node.HtmlBlock
import org.commonmark.node.HtmlInline
import org.commonmark.node.Image
import org.commonmark.node.IndentedCodeBlock
import org.commonmark.node.Link
import org.commonmark.node.LinkReferenceDefinition
import org.commonmark.node.ListBlock
import org.commonmark.node.ListItem
import org.commonmark.node.Node
import org.commonmark.node.OrderedList
import org.commonmark.node.Paragraph
import org.commonmark.node.SoftLineBreak
import org.commonmark.node.StrongEmphasis
import org.commonmark.node.Text
import org.commonmark.node.ThematicBreak
import org.commonmark.parser.Parser

/**
 * 回复正文的最小 markdown:段落、围栏代码块、行内代码、标题(加粗)、无序 / 有序列表、引用、分隔线。
 * 同步解析、自己渲染(结构借 herdr 的 ui/markdown,不整份搬):草稿在流式追加,每帧都要真实高度。
 * 没做的:表格、语法高亮、可点的链接(链接只取文字,不点也不联网)、图片(DESIGN.md「Do's and Don'ts」)。
 * 样式只从 [VelaType] 取:标题用 bodyStrong、代码用 mono、行内代码用 mono。
 */
private val parser: Parser = Parser.builder().build()

/** 渲染一段 markdown 正文 */
@Composable
fun MarkdownText(
    text: String,
    modifier: Modifier = Modifier,
) {
    val root = remember(text) { parser.parse(text) }
    Column(modifier, verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
        renderBlocks(root)
    }
}

@Composable
private fun renderBlocks(parent: Node) {
    var child = parent.firstChild
    while (child != null) {
        renderBlock(child)
        child = child.next
    }
}

@Composable
private fun renderBlock(node: Node) {
    when (node) {
        is Heading -> Text(text = inlineText(node), style = VelaType.bodyStrong, color = VelaColors.primary)
        is Paragraph -> Text(text = inlineText(node), style = VelaType.body, color = VelaColors.primary)
        is FencedCodeBlock -> codeBlock(code = node.literal.trimEnd('\n'))
        is IndentedCodeBlock -> codeBlock(code = node.literal.trimEnd('\n'))
        is BlockQuote -> quote(node)
        is BulletList -> list(node, ordered = false)
        is OrderedList -> list(node, ordered = true)
        is ThematicBreak ->
            HorizontalDivider(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(vertical = DesignTokens.Spacing.xs.dp),
                thickness = Hairline,
                color = VelaColors.glassEdge,
            )

        // 不渲染的:原样 HTML、图片、链接定义;空段落也跳过
        is HtmlBlock -> Unit
        is Image -> Unit
        is LinkReferenceDefinition -> Unit
        else -> if (node.firstChild != null) renderBlocks(node)
    }
}

/** 代码块:等宽、一层白阶、小圆角 */
@Composable
private fun codeBlock(code: String) {
    val shape = RoundedCornerShape(DesignTokens.Radius.sm.dp)
    Text(
        text = code,
        style = VelaType.mono,
        color = VelaColors.primary,
        modifier =
        Modifier
            .fillMaxWidth()
            .background(VelaColors.fill, shape)
            .padding(
                horizontal = DesignTokens.Spacing.md.dp,
                vertical = DesignTokens.Spacing.sm.dp,
            ),
    )
}

/** 引用:左边一道细线,里面的字弱一档 */
@Composable
private fun quote(node: BlockQuote) {
    Row {
        Box(
            Modifier
                .width(Hairline)
                .background(VelaColors.glassEdge),
        )
        Column(
            Modifier.padding(start = DesignTokens.Spacing.md.dp),
            verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp),
        ) {
            renderBlocks(node)
        }
    }
}

/** 列表:圆点 / 序号与正文同宽排,紧凑列表项之间不留距 */
@Composable
private fun list(
    node: ListBlock,
    ordered: Boolean,
) {
    Column(verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp)) {
        var number = if (node is OrderedList) node.startNumber else 0
        var child = node.firstChild
        while (child != null) {
            val item = child
            if (item is ListItem) {
                Row {
                    Text(
                        text = if (ordered) "$number." else "•",
                        style = VelaType.body,
                        color = VelaColors.textSecondary,
                        modifier = Modifier.padding(end = DesignTokens.Spacing.sm.dp),
                    )
                    Column(
                        verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp),
                        modifier = Modifier.weight(1f),
                    ) {
                        renderBlocks(item)
                    }
                }
            }
            number += 1
            child = child.next
        }
    }
}

/** 行内:粗体、斜体、行内代码;链接只取文字(不点、不联网);软换行当空格 */
fun inlineText(node: Node): AnnotatedString =
    buildAnnotatedString {
        renderInline(node, this)
    }

private fun renderInline(
    node: Node,
    out: AnnotatedString.Builder,
) {
    var child = node.firstChild
    while (child != null) {
        when (val part = child) {
            is Text -> out.append(part.literal)

            is SoftLineBreak -> out.append(' ')

            is HardLineBreak -> out.append('\n')

            is StrongEmphasis -> out.withStyle(SpanStyle(fontWeight = FontWeight.Bold)) { renderInline(part, out) }

            is Emphasis -> out.withStyle(SpanStyle(fontStyle = FontStyle.Italic)) { renderInline(part, out) }

            is Code ->
                out.withStyle(
                    SpanStyle(fontFamily = VelaType.mono.fontFamily, fontSize = VelaType.mono.fontSize),
                ) { append(part.literal) }

            // 链接只当文字;图片不加载(DESIGN.md「Do's and Don'ts」);原样 HTML 不出
            is Link -> renderInline(part, out)

            is Image -> Unit

            is HtmlInline -> Unit

            else -> if (part.firstChild != null) renderInline(part, out) else out.append(literalOf(part))
        }
        child = child.next
    }
}

/** 文本类节点的字面内容(基类 Node 没有这个属性,只有具体节点有) */
private fun literalOf(node: Node): String =
    when (node) {
        is Text -> node.literal
        is Code -> node.literal
        is HtmlBlock -> node.literal
        is HtmlInline -> node.literal
        else -> ""
    }
