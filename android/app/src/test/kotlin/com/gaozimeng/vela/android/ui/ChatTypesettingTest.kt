package com.gaozimeng.vela.android.ui

import androidx.activity.ComponentActivity
import androidx.compose.ui.layout.FirstBaseline
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.text.font.FontWeight
import com.gaozimeng.vela.android.chat.ConversationState
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.net.VersionInfo
import com.gaozimeng.vela.android.proto.EventLabel
import com.gaozimeng.vela.android.proto.Row
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** 版面:表头与标题加粗、同一行按首行基线对齐、连着的话与来源标签挨着它那一轮 */
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30], qualifiers = "w432dp-h936dp-port-xhdpi", fontScale = 0.91f)
class ChatTypesettingTest {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    @After
    fun tearDown() {
        scope.cancel()
    }

    private fun setPage(vararg rows: Row) {
        val chat = chatWith(scope, ConversationState(rows = rows.toList()))
        compose.setContent {
            VelaTheme {
                ChatScreen(
                    chat = chat,
                    linkState = LinkState.Connected("100.119.43.15:7791", VersionInfo("0.9.0", "42", "vela.remote.v1", 1), 0, 0),
                    macName = "测试的 Mac",
                    onOpenStatus = {},
                    now = 60_000,
                )
            }
        }
        compose.waitForIdle()
    }

    private fun layoutOf(text: String): TextLayoutResult {
        val results = mutableListOf<TextLayoutResult>()
        compose.onNodeWithText(text).fetchSemanticsNode().config[SemanticsActions.GetTextLayoutResult].action?.invoke(results)
        return results.first()
    }

    private fun bounds(text: String) = compose.onNodeWithText(text).fetchSemanticsNode().boundsInRoot

    /** 画出来用的那条首行基线(布局节点报的对齐线;文字语义里另排的那份不算数) */
    private fun baseline(text: String): Float {
        val node = compose.onNodeWithText(text).fetchSemanticsNode()
        return node.positionInRoot.y + compose.runOnIdle { node.getAlignmentLinePosition(FirstBaseline) }
    }

    @Test
    fun headingsAndTableHeadersAreBold() {
        setPage(replyRow(1, "## 三个层\n\n### 小节\n\n| 层 |\n|---|\n| 运营 |"))

        for (text in listOf("三个层", "小节", "层")) assertEquals(text, FontWeight.Bold, layoutOf(text).layoutInput.style.fontWeight)
    }

    @Test
    fun cellsOfOneRowShareTheFirstBaseline() {
        val long = "客户信息、员工管理、财务管理、模型资源管理、账务系统"
        setPage(replyRow(1, "| 层 | 模块 |\n|---|---|\n| 运营平台 | $long |"))

        assertEquals(baseline("运营平台"), baseline(long), 0.5f)
    }

    @Test
    @Config(qualifiers = "w360dp-h760dp-port-440dpi", fontScale = 1f)
    fun listMarkersSitOnTheBaselineOfTheirItem() {
        setPage(replyRow(1, "1. 上午写周报\n2. **配置**:建一个"))

        assertEquals(baseline("上午写周报"), baseline("1."), 0.5f)
        assertEquals(baseline("配置:建一个"), baseline("2."), 0.5f)
    }

    @Test
    fun thingsSaidInARowStayTogetherAndALabelSitsWithItsTurn() {
        val label =
            Row
                .newBuilder()
                .setId(4)
                .setEventLabel(EventLabel.newBuilder().setTitle("每晚的盘点").setSourceLabel("定时"))
                .setGrouping(replyRow(4, "").grouping)
                .build()
        setPage(replyRow(1, "上一轮"), saidRow(2, "第一句"), saidRow(3, "第二句"), label, replyRow(5, "盘点好了", turnId = 4))
        val density = compose.density.density

        val between = (bounds("第二句").top - bounds("第一句").bottom) / density
        // 脚注行从一行小字变成了 48dp 触控区的操作行(时间加「复制」),连着的两句照新行高放宽
        assertTrue("连着的两句隔 $between", between <= 80f)
        val above = bounds("定时 · 每晚的盘点").top - bounds("第二句").bottom
        val below = bounds("盘点好了").top - bounds("定时 · 每晚的盘点").bottom
        assertTrue("标签上面 $above、下面 $below", above >= below + 8 * density)
    }
}
