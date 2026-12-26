package com.gaozimeng.vela.android.ui.components

import android.view.HapticFeedbackConstants
import android.view.View
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** 从底部拉上来的面板:跟手、内容与面板是一个手势、按得住、到头软软地弹(DESIGN.md「Mobile (Android)」的动效) */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class DragSheetTest {
    @get:Rule
    val compose = createComposeRule()

    private var open by mutableStateOf(true)
    private var empty by mutableStateOf(false)
    private var closes = 0
    private val clicked = mutableListOf<Int>()
    private var sideways = 0
    private lateinit var view: View

    private fun show(content: @Composable ColumnScope.() -> Unit = { Rows() }) {
        compose.setContent {
            view = LocalView.current
            VelaTheme {
                Box(Modifier.fillMaxSize().pointerInput(Unit) { detectHorizontalDragGestures { _, _ -> sideways += 1 } }) {
                    DragSheet(
                        state = rememberSheetState(open),
                        open = open,
                        onOpen = { open = true },
                        onClose = {
                            closes += 1
                            open = false
                        },
                        onTop = true,
                        heightFraction = 0.85f,
                        grabTag = "grab",
                        panelTag = "panel",
                        header = { Text("现在") },
                        content = content,
                    )
                }
            }
        }
        compose.waitForIdle()
    }

    @Composable
    private fun ColumnScope.Rows() {
        if (empty) {
            Text("还没有任务")
        } else {
            LazyColumn(Modifier.weight(1f).fillMaxWidth()) {
                items(40) { row -> Text("第 $row 行", Modifier.height(48.dp).clickable { clicked += row }) }
            }
        }
    }

    private fun top() = compose.onNodeWithTag("grab").fetchSemanticsNode().boundsInRoot.top

    /** 拿靠后一点的一行当尺:滚掉几行它还在 */
    private fun rowTop() = compose.onNodeWithText("第 4 行").fetchSemanticsNode().boundsInRoot.top

    private fun down(y: Float = CONTENT) = touch { down(Offset(300f, y)) }

    /** 一小步一小步挪,手走多少就是多少 */
    private fun move(dy: Float) = touch { repeat(STEPS) { moveBy(Offset(0f, dy / STEPS)) } }

    /** 停住再松手:不带速度 */
    private fun lift() =
        touch {
            advanceEventTime(300)
            moveBy(Offset.Zero)
            up()
        }

    private fun touch(gesture: androidx.compose.ui.test.TouchInjectionScope.() -> Unit) {
        compose.onRoot().performTouchInput(gesture)
        compose.waitForIdle()
    }

    private fun flick(
        dy: Float,
        y: Float = CONTENT,
    ) = touch {
        down(Offset(300f, y))
        repeat(4) { moveBy(Offset(0f, dy / 4), delayMillis = 8) }
        up()
    }

    private fun near(
        expected: Float,
        actual: Float,
        slack: Float = SLOP,
    ) = assertTrue("要 $expected,实际 $actual", kotlin.math.abs(expected - actual) <= slack)

    @Test
    fun draggingTheListDownMovesThePanelWithTheFinger() {
        show()
        val rest = top()
        down()
        move(500f)
        near(rest + 500f, top())
        lift()

        assertEquals(1, closes)
        compose.onNodeWithTag("panel").assertDoesNotExist()
    }

    @Test
    fun theListScrollsFirstThenThePanelThenBackInOneGesture() {
        show()
        val rest = top()
        val row = rowTop()
        down()
        move(-300f)
        lift()
        near(rest, top(), 1f)
        val scrolled = row - rowTop()

        down(CONTENT - 300f)
        move(scrolled + 300f)
        near(row, rowTop() - (top() - rest), 1f)
        near(rest + 300f, top())
        val pulled = top()

        move(-100f)
        near(pulled - 100f, top(), 2f)
        near(row, rowTop() - (top() - rest), 2f)

        move(-400f)
        near(rest, top(), 1f)
        assertTrue("面板回位后列表接着滚", rowTop() < row - 100f)
        lift()
        assertEquals(0, closes)
    }

    @Test
    fun theListsOwnInertiaDoesNotCloseThePanel() {
        show()
        val rest = top()
        down(1400f)
        move(-900f)
        lift()

        flick(300f)

        // 手只走了三百,剩下的是惯性滑到顶的
        compose.onNodeWithText("第 0 行").assertIsDisplayed()
        near(rest, top(), 1f)
        assertEquals(0, closes)
    }

    @Test
    fun aFlickCloses() {
        show()
        flick(160f)

        assertEquals(1, closes)
    }

    @Test
    fun aSmallDragSpringsBack() {
        show()
        val rest = top()
        down()
        move(120f)
        near(rest + 120f, top())
        lift()

        near(rest, top(), 1f)
        assertEquals(0, closes)
    }

    /** 开到一半:停表,走几帧 */
    private fun halfway(): Float {
        open = false
        show()
        compose.mainClock.autoAdvance = false
        compose.runOnUiThread { open = true }
        compose.waitForIdle()
        repeat(10) { compose.mainClock.advanceTimeByFrame() }
        return top()
    }

    @Test
    fun pressingTheContentStopsItAndLettingGoFinishesWithoutAClick() {
        halfway()
        down(1400f)
        compose.mainClock.advanceTimeByFrame()
        val held = top()
        assertTrue("停在半路:$held", held > REST + 50f && held < 1400f)
        compose.mainClock.advanceTimeBy(500)
        near(held, top(), 1f)

        touch { up() }
        compose.mainClock.autoAdvance = true
        compose.waitForIdle()

        // 停下时露出过了三分之二就开完,否则收回去
        if (1f - (held - REST) / PANEL >= 0.65f) {
            assertTrue(open)
            near(REST, top(), 1f)
        } else {
            assertTrue(!open)
            compose.onNodeWithTag("panel").assertDoesNotExist()
        }
        assertEquals(emptyList<Int>(), clicked)
    }

    @Test
    fun aTapJustAsItStartsClosingLeavesNothingStuck() {
        show()
        compose.mainClock.autoAdvance = false
        compose.runOnUiThread { open = false }
        compose.waitForIdle()
        compose.mainClock.advanceTimeByFrame()
        down(1400f)
        touch { up() }
        compose.mainClock.autoAdvance = true
        compose.waitForIdle()

        if (!open) {
            compose.onNodeWithTag("panel").assertDoesNotExist()
        } else {
            near(REST, top(), 1f)
            compose.onNodeWithText("第 4 行").performClick()
            assertEquals(listOf(4), clicked)
        }
    }

    @Test
    fun aHeldPanelCanBeDragged() {
        halfway()
        down(1400f)
        compose.mainClock.advanceTimeByFrame()
        val held = top()
        move(-100f)
        compose.mainClock.advanceTimeByFrame()

        near(held - 100f, top())
    }

    @Test
    fun theEmptyPanelCanBeDragged() {
        empty = true
        show()
        val rest = top()
        down()
        move(500f)
        near(rest + 500f, top())
        lift()

        assertEquals(1, closes)
    }

    @Test
    fun contentLeavingMidDragDoesNotStrandThePanel() {
        show()
        val rest = top()
        down()
        move(150f)
        empty = true
        compose.waitForIdle()
        move(20f)
        lift()

        near(rest, top(), 1f)
    }

    @Test
    fun pullingTheTitleUpPastTheTopStretchesALittleWithoutAGap() {
        show()
        val rest = top()
        down(rest + 20f)
        move(-600f)
        val stretched = rest - top()
        assertTrue("拉出 $stretched", stretched > 10f && stretched <= STRETCH)
        val panel = compose.onNodeWithTag("panel").fetchSemanticsNode().boundsInRoot
        val bottom = compose.onRoot().fetchSemanticsNode().boundsInRoot.bottom
        assertTrue("底下露缝:${panel.bottom} < $bottom", panel.bottom >= bottom - 1f)
        lift()

        near(rest, top(), 1f)
        assertEquals(0, closes)
    }

    @Test
    fun arrivingTapsOnlyOncePerOpening() {
        open = false
        show()
        open = true
        compose.waitForIdle()
        assertEquals(HapticFeedbackConstants.CONTEXT_CLICK, org.robolectric.Shadows.shadowOf(view).lastHapticFeedbackPerformed())
        view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)

        down()
        move(100f)
        lift()

        assertEquals(HapticFeedbackConstants.LONG_PRESS, org.robolectric.Shadows.shadowOf(view).lastHapticFeedbackPerformed())
    }

    @Test
    fun sidewaysLeftoversStayInThePanel() {
        show {
            Row(Modifier.horizontalScroll(rememberScrollState()).testTag("wide")) {
                Text("宽", Modifier.width(500.dp).height(48.dp))
            }
        }
        val y = compose.onNodeWithTag("wide").fetchSemanticsNode().boundsInRoot.center.y
        touch {
            down(Offset(100f, y))
            repeat(10) { moveBy(Offset(50f, 0f)) }
            up()
        }

        assertEquals(0, sideways)
    }

    private companion object {
        /** 列表中段的一点 */
        const val CONTENT = 700f
        const val STEPS = 20

        /** 开着时把手行的顶边,与面板的高(760dp 屏的 85%) */
        const val REST = 260f
        const val PANEL = 1292f

        /** 起手那一下系统要认成拖,走掉的距离 */
        const val SLOP = 33f

        /** 24dp */
        const val STRETCH = 48f
    }
}
