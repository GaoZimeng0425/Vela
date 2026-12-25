package com.gaozimeng.vela.android.ui.markdown

import android.content.ClipboardManager
import android.content.Context
import android.graphics.Bitmap
import androidx.activity.ComponentActivity
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.UriHandler
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.click
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTouchInput
import com.gaozimeng.vela.android.ui.drawPage
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.shadows.ShadowToast

@GraphicsMode(GraphicsMode.Mode.NATIVE)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30], qualifiers = "w432dp-h936dp-port-xhdpi")
class MarkdownRenderTest {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    private val opened = mutableListOf<String>()
    private var failToOpen = false

    private fun render(markdown: String) {
        val handler =
            object : UriHandler {
                override fun openUri(uri: String) {
                    require(!failToOpen) { "no activity" }
                    opened += uri
                }
            }
        compose.setContent {
            VelaTheme {
                CompositionLocalProvider(LocalUriHandler provides handler) {
                    MarkdownText(markdown, Modifier.fillMaxSize().background(VelaColors.backdrop))
                }
            }
        }
    }

    private val scrollsSideways = SemanticsMatcher.keyIsDefined(SemanticsProperties.HorizontalScrollAxisRange)

    private fun sidewaysRange(): Float =
        compose.onNode(scrollsSideways).fetchSemanticsNode().config[SemanticsProperties.HorizontalScrollAxisRange].maxValue()

    @Test
    fun aTableShowsItsCellsAndNoPipes() {
        render("| 层 | 角色 |\n|---|---|\n| 基础设施 | 运行 |")

        for (cell in listOf("层", "角色", "基础设施", "运行")) compose.onNodeWithText(cell).assertIsDisplayed()
        compose.onAllNodesWithText("|", substring = true).assertCountEquals(0)
        // 放得下就不用横向滚
        assertEquals(0f, sidewaysRange())
        val header = compose.onNodeWithText("层").fetchSemanticsNode().boundsInRoot
        val body = compose.onNodeWithText("基础设施").fetchSemanticsNode().boundsInRoot
        assertEquals("同一列左缘对齐", header.left, body.left, 1f)
    }

    /** 列少、字多:换行,不横向滚 */
    @Test
    fun longCellsWrapInsteadOfWidening() {
        val long = "客户信息、员工管理、财务管理、模型资源管理".repeat(2)
        render("| 层 | 模块 |\n|---|---|\n| 运营 | $long |")

        val cell = compose.onNodeWithText(long).fetchSemanticsNode().boundsInRoot
        // 同一行的单元格同高,拿表头那一行比
        val short = compose.onNodeWithText("层").fetchSemanticsNode().boundsInRoot
        assertTrue("换了行", cell.height > short.height * 1.5f)
        assertEquals(0f, sidewaysRange())
    }

    @Test
    fun manyColumnsScrollSidewaysInsideTheReply() {
        val head = (1..8).joinToString("|") { "第 $it 列的名字" }
        render("|$head|\n|${"---|".repeat(8)}\n|$head|")

        assertTrue(sidewaysRange() > 0f)
        val table = compose.onNode(scrollsSideways).fetchSemanticsNode().boundsInRoot
        assertTrue("表格不撑宽外面", table.width <= compose.activity.window.decorView.width)
    }

    @Test
    fun tappingALinkOpensItInTheSystem() {
        render("[文档](https://example.com/a)")

        compose.onNodeWithText("文档 (example.com)").performTouchInput { click(centerLeft.copy(x = 8f)) }

        compose.runOnIdle { assertEquals(listOf("https://example.com/a"), opened) }
    }

    @Test
    fun aCodeBlockCopiesExactlyItsCode() {
        render("```sh\ngit status\nls\n```")

        compose.onNodeWithText("复制").performClick()

        compose.onNodeWithText("已复制").assertIsDisplayed()
        val clipboard = compose.activity.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        assertEquals("git status\nls", clipboard.primaryClip?.getItemAt(0)?.text?.toString())
    }

    /** 引用左边那道线画得出来 */
    @Test
    fun aQuoteHasABarAlongItsWholeHeight() {
        render("> 第一行\n>\n> 第二段")

        val first = compose.onNodeWithText("第一行").fetchSemanticsNode().boundsInRoot
        val last = compose.onNodeWithText("第二段").fetchSemanticsNode().boundsInRoot
        val page: Bitmap = compose.runOnIdle { compose.activity.drawPage() }
        val blank = page.getPixel(page.width - 1, page.height - 1)
        for (y in listOf(first.center.y, (first.bottom + last.top) / 2, last.center.y)) {
            val left = (0 until first.left.toInt()).map { page.getPixel(it, y.toInt()) }
            assertNotEquals("y=$y 这一行左边没有线", emptyList<Int>(), left.filter { it != blank })
        }
    }

    @Test
    fun aQuotedTableStillRenders() {
        render("> | a | b |\n> |---|---|\n> | c | d |")

        compose.onNodeWithText("d").assertIsDisplayed()
    }

    @Test
    fun aLinkNoAppCanOpenSaysSo() {
        failToOpen = true
        render("[文档](https://example.com/a)")

        compose.onNodeWithText("文档 (example.com)").performTouchInput { click(centerLeft.copy(x = 8f)) }

        compose.runOnIdle { assertEquals("手机上没有能打开这个链接的应用", ShadowToast.getTextOfLatestToast()) }
    }
}
