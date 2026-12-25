package com.gaozimeng.vela.android.ui.now

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import com.gaozimeng.vela.android.proto.TaskColumn
import com.gaozimeng.vela.android.tasks.NowLine
import com.gaozimeng.vela.android.tasks.NowTone
import com.gaozimeng.vela.android.ui.card
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** 「现在」条:换步最快一秒一次、做完停三秒再收、没有就不占地方 */
@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class NowBarTest {
    @get:Rule
    val compose = createComposeRule()

    private fun line(detail: String) = NowLine("a", "周报", detail, NowTone.Working, "1 件")

    @Test
    fun stepsAreAtMostOneASecondAndSkipTheOnesBetween() {
        var shown by mutableStateOf(line("第一步"))
        compose.mainClock.autoAdvance = false
        compose.setContent { VelaTheme { NowBar(line = shown, onOpen = {}) } }
        compose.mainClock.advanceTimeBy(1_200)

        compose.runOnUiThread { shown = line("第二步") }
        compose.waitForIdle()
        compose.mainClock.advanceTimeBy(300)
        compose.onNodeWithText("第二步").assertExists()

        compose.runOnUiThread { shown = line("第三步") }
        compose.waitForIdle()
        compose.mainClock.advanceTimeBy(100)
        compose.runOnUiThread { shown = line("第四步") }
        compose.waitForIdle()
        compose.mainClock.advanceTimeBy(100)
        compose.onNodeWithText("第三步").assertDoesNotExist()
        compose.onNodeWithText("第四步").assertDoesNotExist()

        compose.mainClock.advanceTimeBy(1_200)
        compose.onNodeWithText("第四步").assertExists()
        compose.onNodeWithText("第三步").assertDoesNotExist()
    }

    @Test
    fun nothingTakesNoRoom() {
        compose.setContent { VelaTheme { NowBar(line = null, onOpen = {}) } }
        compose.onNodeWithText("周报").assertDoesNotExist()
    }

    @Test
    fun aFinishedTaskStaysThreeSecondsThenLeaves() {
        val running = card("a", TaskColumn.TASK_COLUMN_RUNNING, "进行中", "周报", "desktop")
        var cards by mutableStateOf(listOf(running))
        compose.mainClock.autoAdvance = false
        compose.setContent {
            VelaTheme { NowBar(line = rememberNowLine(cards, emptyList(), offline = false), onOpen = {}) }
        }
        compose.mainClock.advanceTimeBy(500)
        compose.runOnUiThread {
            cards = listOf(card("a", TaskColumn.TASK_COLUMN_COMPLETED, "完成", "周报", "desktop", version = 2, conclusion = "写好了"))
        }
        compose.waitForIdle()
        compose.mainClock.advanceTimeBy(1_000)
        compose.onNodeWithText("写好了").assertExists()
        compose.mainClock.advanceTimeBy(3_000)
        compose.onNodeWithText("写好了").assertDoesNotExist()
    }
}
