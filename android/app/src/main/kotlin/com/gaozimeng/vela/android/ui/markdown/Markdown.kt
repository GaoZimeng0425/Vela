package com.gaozimeng.vela.android.ui.markdown

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import org.commonmark.ext.gfm.strikethrough.StrikethroughExtension
import org.commonmark.ext.gfm.tables.TableBlock
import org.commonmark.ext.gfm.tables.TablesExtension
import org.commonmark.node.BlockQuote
import org.commonmark.node.BulletList
import org.commonmark.node.FencedCodeBlock
import org.commonmark.node.Heading
import org.commonmark.node.HtmlBlock
import org.commonmark.node.IndentedCodeBlock
import org.commonmark.node.LinkReferenceDefinition
import org.commonmark.node.ListBlock
import org.commonmark.node.ListItem
import org.commonmark.node.Node
import org.commonmark.node.OrderedList
import org.commonmark.node.Paragraph
import org.commonmark.node.ThematicBreak
import org.commonmark.parser.Parser

/**
 * 回复正文的 markdown:段落、标题、列表、引用、分隔线、围栏代码块(带复制)、GFM 的表格与删除线;
 * 行内的链接与样式见 [inlineText]。同步解析、自己渲染(结构借 herdr 的 ui/markdown,不整份搬):
 * 草稿在流式追加,每帧都要真实高度。没做的:语法高亮、图片(DESIGN.md「Do's and Don'ts」)。
 * 字号只从 [VelaType] 取:一、二级标题用 lead,其余标题用 body,都加粗;代码用 mono。
 */
private val parser: Parser =
    Parser.builder().extensions(listOf(TablesExtension.create(), StrikethroughExtension.create())).build()

fun parseMarkdown(text: String): Node = parser.parse(text.withoutDirectionControls())

/** 方向控制符能把后面的主机名倒着排,整段回复(连代码块)都不留 */
internal fun String.withoutDirectionControls(): String = replace(DirectionControls, "")

private val DirectionControls = Regex("[\\u202A-\\u202E\\u2066-\\u2069]")

/** 渲染一段 markdown 正文 */
@Composable
fun MarkdownText(
    text: String,
    modifier: Modifier = Modifier,
) {
    val root = remember(text) { parseMarkdown(text) }
    SafeLinks {
        Column(modifier, verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
            renderBlocks(root, VelaColors.primary)
        }
    }
}

/** [ink]:这一层的字色,引用里弱一档 */
@Composable
private fun renderBlocks(
    parent: Node,
    ink: Color,
) {
    var child = parent.firstChild
    while (child != null) {
        renderBlock(child, ink)
        child = child.next
    }
}

@Composable
private fun renderBlock(
    node: Node,
    ink: Color,
) {
    when (node) {
        is Heading ->
            Text(
                text = inlineText(node),
                // 中文字体多半没有中等字重,500 画出来和正文一样细:加粗用 Bold,同行内加粗
                style = (if (node.level <= 2) VelaType.lead else VelaType.body).copy(fontWeight = FontWeight.Bold),
                color = ink,
                // 标题与上一段之间多让一点,归到它下面那一段
                modifier = Modifier.padding(top = if (node.previous == null) 0.dp else DesignTokens.Spacing.xs.dp),
            )

        is Paragraph -> Text(text = inlineText(node), style = VelaType.body, color = ink)
        is FencedCodeBlock -> ReplyCode(code = node.literal.trimEnd('\n'), language = node.info.orEmpty().substringBefore(' '))
        is IndentedCodeBlock -> ReplyCode(code = node.literal.trimEnd('\n'), language = "")
        is TableBlock -> MarkdownTable(node)
        is BlockQuote -> quote(node)
        is BulletList -> list(node, ordered = false, ink = ink)
        is OrderedList -> list(node, ordered = true, ink = ink)
        is ThematicBreak ->
            HorizontalDivider(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(vertical = DesignTokens.Spacing.xs.dp),
                thickness = Hairline,
                color = VelaColors.glassEdge,
            )

        // 不渲染 HTML,原样当字出(注释除外)
        is HtmlBlock ->
            if (!node.literal.startsWith("<!--")) Text(text = node.literal.trimEnd(), style = VelaType.body, color = ink)

        is LinkReferenceDefinition -> Unit
        else -> if (node.firstChild != null) renderBlocks(node, ink)
    }
}

/** 引用:左边一道竖条(照 Mac 的胶囊条),里面的字弱一档。竖条画在背后,跟着内容多高就多高 */
@Composable
private fun quote(node: BlockQuote) {
    Column(
        Modifier
            .fillMaxWidth()
            .drawBehind {
                val width = DesignTokens.Spacing.xs.dp.toPx()
                drawRoundRect(VelaColors.fillEmphasis, size = Size(width, size.height), cornerRadius = CornerRadius(width / 2))
            }
            .padding(start = DesignTokens.Spacing.lg.dp),
        verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp),
    ) {
        renderBlocks(node, VelaColors.textSecondary)
    }
}

/** 列表:圆点 / 序号与正文同宽排,紧凑列表项之间不留距 */
@Composable
private fun list(
    node: ListBlock,
    ordered: Boolean,
    ink: Color,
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
                        // 序号与这一项的首行按基线对齐
                        modifier = Modifier.padding(end = DesignTokens.Spacing.sm.dp).alignByBaseline(),
                    )
                    Column(
                        verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp),
                        modifier = Modifier.weight(1f).alignByBaseline(),
                    ) {
                        renderBlocks(item, ink)
                    }
                }
            }
            number += 1
            child = child.next
        }
    }
}
