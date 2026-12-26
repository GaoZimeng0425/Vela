package com.gaozimeng.vela.android.ui

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performTouchInput
import com.gaozimeng.vela.android.tasks.TaskStepDetail
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** 「这一步的全文」与「现在」面板同一个壳:跟手拖走 */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class TaskStepSheetTest {
    @get:Rule
    val compose = createComposeRule()

    private var detail by mutableStateOf<TaskStepDetail?>(null)
    private var closes = 0

    private fun show(shown: TaskStepDetail) {
        detail = shown
        compose.setContent {
            VelaTheme {
                TaskStepDetailHost(detail = detail, onClose = {
                    closes += 1
                    detail = null
                })
            }
        }
        compose.waitForIdle()
    }

    private val long = TaskStepDetail(loading = false, text = (1..200).joinToString("\n") { "第 $it 行" }, usage = null)

    private fun top() = compose.onNodeWithTag("step-grab").fetchSemanticsNode().boundsInRoot.top

    private fun drag(dy: Float) {
        compose.onRoot().performTouchInput {
            down(Offset(300f, 900f))
            repeat(20) { moveBy(Offset(0f, dy / 20)) }
        }
        compose.waitForIdle()
    }

    private fun lift() {
        compose.onRoot().performTouchInput {
            advanceEventTime(300)
            moveBy(Offset.Zero)
            up()
        }
        compose.waitForIdle()
    }

    private fun draggedAway() {
        val rest = top()
        drag(500f)
        assertEquals(rest + 500f, top(), SLOP)
        lift()

        assertEquals(1, closes)
        compose.onNodeWithTag("step-panel").assertDoesNotExist()
    }

    @Test
    fun theTextAtItsTopDragsTheSheetAway() {
        show(long)
        draggedAway()
    }

    @Test
    fun theLoadingSheetCanBeDraggedToo() {
        show(TaskStepDetail(loading = true, text = "", usage = null))
        draggedAway()
    }

    @Test
    fun aScrolledTextScrollsBackBeforeTheSheetMoves() {
        show(long)
        val rest = top()
        drag(-500f)
        lift()
        drag(200f)

        assertEquals(rest, top(), 1f)
        lift()
        assertEquals(0, closes)
    }

    /** 手指还按着、面板拖下去一点时被别处收掉(叉、返回、被别的页盖住):松手不能把它判回全开 */
    @Test
    fun closedFromOutsideWhileDraggedItStillLeaves() {
        show(long)
        drag(60f)
        compose.mainClock.autoAdvance = false
        compose.runOnUiThread { detail = null }
        compose.waitForIdle()
        repeat(8) { compose.mainClock.advanceTimeByFrame() }
        compose.onRoot().performTouchInput { up() }
        compose.mainClock.autoAdvance = true
        compose.waitForIdle()

        compose.onNodeWithTag("step-panel").assertDoesNotExist()
    }

    private companion object {
        const val SLOP = 33f
    }
}
