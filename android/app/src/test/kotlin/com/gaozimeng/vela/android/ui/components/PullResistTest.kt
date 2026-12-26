package com.gaozimeng.vela.android.ui.components

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.material3.Text
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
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

/** 拖不走的面板(底部那一叠审批卡):往下拉有阻力地跟一点,松手弹回 */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class PullResistTest {
    @get:Rule
    val compose = createComposeRule()

    private val list = LazyListState()
    private var clicks = 0

    private fun show() {
        compose.setContent {
            VelaTheme {
                Column(Modifier.fillMaxSize().pullResist()) {
                    Text("空白上面", Modifier.fillMaxWidth().height(100.dp).testTag("blank"))
                    LazyColumn(Modifier.fillMaxWidth().height(300.dp), state = list) {
                        items(40) { row -> Text("第 $row 行", Modifier.fillMaxWidth().height(48.dp).clickable { clicks += 1 }) }
                    }
                }
            }
        }
        compose.waitForIdle()
    }

    /** 整块挪下去了多少 */
    private fun shift() = compose.onNodeWithTag("blank").fetchSemanticsNode().boundsInRoot.top

    private fun touch(gesture: androidx.compose.ui.test.TouchInjectionScope.() -> Unit) {
        compose.onRoot().performTouchInput(gesture)
        compose.waitForIdle()
    }

    private fun move(dy: Float) = touch { repeat(10) { moveBy(Offset(0f, dy / 10)) } }

    @Test
    fun theBlankPartGivesToo() {
        show()
        touch { down(Offset(300f, 50f)) }
        move(400f)

        assertTrue("挪了 ${shift()}", shift() > 10f && shift() <= 96f)
    }

    @Test
    fun pushingBackTakesUpThePullBeforeTheContentScrolls() {
        show()
        touch { down(Offset(300f, 600f)) }
        move(200f)
        val pulled = shift()
        move(-100f)

        assertTrue("拉下 $pulled,推回后 ${shift()}", shift() > 0f && shift() < pulled)
        assertEquals(0, list.firstVisibleItemIndex)
        assertEquals(0, list.firstVisibleItemScrollOffset)

        move(-300f)
        assertEquals(0f, shift(), 0f)
        assertTrue(list.firstVisibleItemIndex > 0 || list.firstVisibleItemScrollOffset > 0)
    }

    @Test
    fun aFlickWhileStillPulledDoesNotSendTheContentFlying() {
        show()
        touch { down(Offset(300f, 600f)) }
        move(400f)
        touch {
            repeat(4) { moveBy(Offset(0f, -25f), delayMillis = 8) }
            up()
        }

        assertEquals(0, list.firstVisibleItemIndex)
        assertEquals(0, list.firstVisibleItemScrollOffset)
    }

    @Test
    fun aTapWhileItSpringsBackDoesNotClick() {
        show()
        touch { down(Offset(300f, 600f)) }
        move(400f)
        compose.mainClock.autoAdvance = false
        compose.onRoot().performTouchInput { up() }
        compose.mainClock.advanceTimeByFrame()
        compose.mainClock.advanceTimeByFrame()
        assertTrue("还在弹", shift() > 0f)
        compose.onRoot().performTouchInput {
            down(Offset(300f, 600f))
            up()
        }
        compose.mainClock.autoAdvance = true
        compose.waitForIdle()

        assertEquals(0, clicks)
        compose.onNodeWithText("第 0 行").assertExists()
    }
}
