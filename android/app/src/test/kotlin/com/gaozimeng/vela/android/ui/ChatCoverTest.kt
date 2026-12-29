package com.gaozimeng.vela.android.ui

import androidx.activity.ComponentActivity
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.click
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipe
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.chat.ConversationState
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.proto.Row
import com.gaozimeng.vela.android.proto.TaskCard
import com.gaozimeng.vela.android.ui.components.ScrimBack
import com.gaozimeng.vela.android.ui.theme.ScrimFade
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** 盖在消息上的几层:顶栏与输入条身后看不见的东西也点不中;换挡的小卡开着时压暗的是整页,连输入条四周 */
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class ChatCoverTest {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val opened = mutableListOf<String>()

    @After
    fun tearDown() {
        scope.cancel()
    }

    private fun setPage(state: ConversationState) {
        compose.setContent {
            ChatScreen(
                chat = chatWith(scope, state),
                linkState = LinkState.Unpaired,
                macName = "测试的 Mac",
                onOpenStatus = {},
                taskCard = { id -> TaskCard.newBuilder().setTaskId(id).setInstruction("任务 $id").build() },
                onOpenTask = { opened += it },
            )
        }
        // 往上翻一截:输入条身后有东西
        compose.onRoot().performTouchInput { swipe(center, center.copy(y = center.y + 260f), durationMillis = 400) }
        compose.waitForIdle()
    }

    private fun composer(): Rect = compose.onNodeWithTag("composer-surface").fetchSemanticsNode().boundsInRoot

    private fun pageBottom(): Float = compose.onRoot().fetchSemanticsNode().boundsInRoot.bottom

    /** 哪张任务卡的范围里有这一点;没有就是 null */
    private fun cardAt(point: Offset): Rect? =
        compose.onAllNodes(hasText("任务 ", substring = true)).fetchSemanticsNodes().map { it.boundsInRoot }.firstOrNull { it.contains(point) }

    @Test
    fun aTaskCardCoveredByTheComposerStripCannotBeOpened() {
        setPage(ConversationState(rows = (1L..20L).map { id -> Row.newBuilder().setId(id).apply { taskBuilder.taskId = "t$id" }.build() }))
        val x = composer().center.x

        // 对照:露着的那张点得开
        val middle = generateSequence(pageBottom() * 0.4f) { it + 8f }.take(20).map { Offset(x, it) }.first { cardAt(it) != null }
        compose.onRoot().performTouchInput { click(middle) }
        compose.runOnIdle { assertEquals(1, opened.size) }

        // 输入条以下直到屏幕底,看不见,但有一张卡在那儿
        val covered = generateSequence(composer().bottom + 2f) { it + 2f }.takeWhile { it < pageBottom() - 1f }.map { Offset(x, it) }.firstOrNull { cardAt(it) != null }
        assertNotNull("输入条底下没有卡,这一条测不出东西", covered)
        compose.onRoot().performTouchInput { click(covered!!) }

        compose.runOnIdle { assertEquals("盖住的卡被点开了", 1, opened.size) }
    }

    @Test
    fun onlyTheSolidPartOfAStripCatchesTaps() {
        var reached = 0
        compose.setContent {
            Box(Modifier.fillMaxSize()) {
                Box(Modifier.fillMaxSize().clickable { reached += 1 })
                ScrimBack(layer = null, blurEnabled = false, fromTop = true, modifier = Modifier.fillMaxWidth()) {
                    Box(Modifier.height(STRIP))
                }
            }
        }
        val solid = with(compose.density) { STRIP.toPx() }
        val fade = with(compose.density) { ScrimFade.toPx() }

        compose.onRoot().performTouchInput { click(Offset(centerX, solid / 2)) }
        compose.runOnIdle { assertEquals("实底没有接住点击", 0, reached) }

        // 渐变那一小段看得见底下,照旧点得到
        compose.onRoot().performTouchInput { click(Offset(centerX, solid + fade / 2)) }
        compose.runOnIdle { assertEquals(1, reached) }
    }

    @Test
    fun openingTheCardDimsTheStripAroundTheComposerToo() {
        setPage(ConversationState(rows = longReplies(12)))
        // 脚注行变成 48dp 的操作行后,最后一行回复不再伸进输入条下方那条导航条带(那里全黑,压不压都黑)。
        // 改量输入条上方朝内容渐出的那一条的右端:渐出区里始终有列表内容透过,压暗前后对比才有意义;
        // 取右端是因为换挡的小卡从左边往上弹(最宽 320dp),别让它自己的亮底冒充没压暗的余晖
        val density = compose.density.density
        val width = compose.onRoot().fetchSemanticsNode().size.width.toFloat()
        val strip = Rect(width - 80f * density, composer().top - 24f * density, width - 8f * density, composer().top - 2f)
        val before = compose.runOnIdle { compose.activity.drawPage().brightest(strip) }
        assertTrue("输入条四周本来就是黑的,这一条测不出东西:$before", before > 5)

        compose.onNodeWithTag("composer-chip").performClick()
        compose.waitForIdle()

        val after = compose.runOnIdle { compose.activity.drawPage().brightest(strip) }
        assertTrue("输入条四周没有跟着压暗:$before → $after", after <= before * 0.6f)
    }

    @Test
    fun tappingBesideTheComposerClosesTheCard() {
        setPage(ConversationState(rows = longReplies(12)))
        compose.onNodeWithTag("composer-chip").performClick()
        compose.onNodeWithTag("picker").assertIsDisplayed()

        val point = Offset(composer().center.x, (composer().bottom + pageBottom()) / 2)
        compose.onRoot().performTouchInput { click(point) }

        compose.onNodeWithTag("picker").assertDoesNotExist()
    }

    @Test
    fun theDimmedLayerHasANameForTheScreenReader() {
        setPage(ConversationState(rows = longReplies(12)))
        compose.onNodeWithTag("composer-chip").performClick()

        compose.onNodeWithContentDescription("关闭").performClick()

        compose.onNodeWithTag("picker").assertDoesNotExist()
    }

    private companion object {
        val STRIP = 80.dp
    }
}
