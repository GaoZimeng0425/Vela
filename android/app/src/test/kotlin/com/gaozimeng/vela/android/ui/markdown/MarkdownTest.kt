package com.gaozimeng.vela.android.ui.markdown

import androidx.compose.ui.text.font.FontWeight
import org.commonmark.node.FencedCodeBlock
import org.commonmark.node.Heading
import org.commonmark.node.Paragraph
import org.commonmark.parser.Parser
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * 回复正文的 markdown:行内(粗体、斜体、行内代码)与解析形状;链接与删除线在 [MarkdownInlineTest]。
 * 块的排版(代码块的底、列表的缩进)由截图回归守着,这里钉文字与样式的读法。
 */
class MarkdownTest {
    private val parser = Parser.builder().build()

    private fun para(markdown: String): Paragraph = parser.parse(markdown).firstChild as Paragraph

    @Test
    fun plainTextComesThroughAsIs() {
        assertEquals("就是一段话。", inlineText(para("就是一段话。")).toString())
    }

    @Test
    fun boldItalicAndInlineCodeKeepTheirText() {
        val text = inlineText(para("**粗** 与 *斜* 与 `码`,[链接](file:///x) 只剩字。"))

        assertEquals("粗 与 斜 与 码,链接 只剩字。", text.toString())

        val bold = text.spanStyles.filter { it.item.fontWeight == FontWeight.Bold }
        assertEquals("「粗」一个粗体段", listOf(0 until 1), bold.map { it.start until it.end })
    }

    /** 行内代码是等宽的一档 */
    @Test
    fun inlineCodeRendersInMonospace() {
        val text = inlineText(para("跑 `git status` 看看"))

        assertEquals("跑 git status 看看", text.toString())
        val mono = text.spanStyles.filter { it.item.fontFamily != null }
        assertEquals("「git status」一段等宽", listOf(2 until 12), mono.map { it.start until it.end })
    }

    /** 软换行当空格,硬换行当换行 */
    @Test
    fun softBreaksBecomeSpaces() {
        assertEquals("两行 一句", inlineText(para("两行\n一句")).toString())
    }

    /** 解析形状:标题、围栏代码块的取法(排版归截图) */
    @Test
    fun blocksParseIntoTheExpectedShapes() {
        val root = parser.parse("# 标题\n\n正文一段\n\n```kotlin\nval x = 1\n```")

        val heading = root.firstChild as Heading
        assertEquals("标题", inlineText(heading).toString())

        val paragraph = heading.next as Paragraph
        assertEquals("正文一段", inlineText(paragraph).toString())

        val code = paragraph.next as FencedCodeBlock
        assertEquals("val x = 1", code.literal.trimEnd('\n'))
        assertEquals("kotlin", code.info)
    }
}
