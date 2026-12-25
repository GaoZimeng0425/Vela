package com.gaozimeng.vela.android.ui.now

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import com.gaozimeng.vela.android.proto.TaskCard
import com.gaozimeng.vela.android.proto.TaskColumn
import com.gaozimeng.vela.android.tasks.NowLine
import com.gaozimeng.vela.android.tasks.NowTone
import com.gaozimeng.vela.android.ui.card
import com.gaozimeng.vela.android.ui.step
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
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
        var shown by mutableStateOf<NowLine?>(line("第一步"))
        compose.setContent { VelaTheme { NowBar(line = shown, onOpen = {}) } }
        compose.onNodeWithTag("now-bar").assertExists()

        compose.runOnUiThread { shown = null }
        compose.waitForIdle()
        compose.onNodeWithTag("now-bar").assertDoesNotExist()
    }

    private fun stepping(
        id: String,
        note: String,
        atMs: Long,
    ) = card(id, TaskColumn.TASK_COLUMN_RUNNING, "进行中", "任务 $id", "desktop", version = atMs)
        .toBuilder()
        .addSteps(step(atMs, "run_script", "终端", note, atMs = atMs))
        .build()

    private fun showCards(cards: () -> List<TaskCard>) {
        compose.mainClock.autoAdvance = false
        compose.setContent {
            VelaTheme { NowBar(line = rememberNowLine(cards(), emptyList(), offline = false), onOpen = {}) }
        }
        compose.mainClock.advanceTimeBy(1_200)
    }

    private fun change(write: () -> Unit) {
        compose.runOnUiThread(write)
        compose.waitForIdle()
    }

    private fun shows(text: String) = compose.onAllNodesWithText(text, substring = true).fetchSemanticsNodes().isNotEmpty()

    @Test
    fun twoTasksTakingTurnsDoNotMakeTheBarJumpAndTheLastStepArrives() {
        var cards by mutableStateOf(listOf(stepping("a", "甲 0", 2), stepping("b", "乙 0", 1)))
        showCards { cards }
        var shownTask = "任务 a"
        val switchedAt = mutableListOf<Long>()
        // 每 300 毫秒一步,每 100 毫秒看一眼条上写的是哪件
        for (i in 1..150) {
            val at = 10L + i
            change {
                cards =
                    if (i % 2 == 0) {
                        listOf(stepping("a", "甲 $i", at), cards[1])
                    } else {
                        listOf(cards[0], stepping("b", "乙 $i", at))
                    }
            }
            repeat(3) {
                compose.mainClock.advanceTimeBy(100)
                val other = if (shownTask == "任务 a") "任务 b" else "任务 a"
                if (shows(other) && !shows(shownTask)) {
                    shownTask = other
                    switchedAt += compose.mainClock.currentTime
                }
            }
        }
        // 几十秒里换过几次件,但两次之间至少隔 5 秒
        val gaps = switchedAt.zipWithNext { from, to -> to - from }
        assertTrue("switched at $switchedAt", switchedAt.size >= 2 && gaps.all { it >= 5_000 })
        compose.mainClock.advanceTimeBy(1_500)
        assertTrue(shows(if (shownTask == "任务 a") "甲 150" else "乙 149"))
    }

    @Test
    fun anotherTaskAlsoWaitsOutTheSecond() {
        var shown by mutableStateOf(line("第一步"))
        showLine { shown }
        change { shown = line("第二步") }
        compose.mainClock.advanceTimeBy(300)

        change { shown = NowLine("b", "月报", "另一件", NowTone.Working, "2 件") }
        compose.mainClock.advanceTimeBy(100)
        assertTrue(!shows("另一件"))
        compose.mainClock.advanceTimeBy(1_200)
        assertTrue(shows("另一件"))
    }

    @Test
    fun waitingForYouDoesNotWaitOutTheSecond() {
        var shown by mutableStateOf(line("第一步"))
        showLine { shown }
        change { shown = line("第二步") }
        compose.mainClock.advanceTimeBy(300)

        change { shown = NowLine("a", "周报", "可以吗", NowTone.Waiting, "等你 1") }
        compose.mainClock.advanceTimeBy(100)
        assertTrue(shows("可以吗"))
    }

    @Test
    fun afterFiveSecondsTheOtherTaskGetsItsTurn() {
        var cards by mutableStateOf(listOf(stepping("a", "甲 0", 2), stepping("b", "乙 0", 1)))
        showCards { cards }
        change { cards = listOf(cards[0], stepping("b", "乙 1", 20)) }
        compose.mainClock.advanceTimeBy(1_500)
        assertTrue("没到点不换", shows("任务 a"))
        compose.mainClock.advanceTimeBy(4_000)
        assertTrue(shows("乙 1"))
    }

    @Test
    fun theSameTaskIsHeldAgainWhenItsTurnRunsOut() {
        var cards by mutableStateOf(listOf(stepping("a", "甲 0", 2), stepping("b", "乙 0", 1)))
        showCards { cards }
        // 盯满 5 秒时走得最近的还是它:重新盯上、重新计时
        compose.mainClock.advanceTimeBy(5_000)
        change { cards = listOf(cards[0], stepping("b", "乙 1", 20)) }
        compose.mainClock.advanceTimeBy(1_500)
        assertTrue(shows("任务 a") && !shows("任务 b"))
    }

    @Test
    fun aTaskTakenUpAgainDropsItsConclusion() {
        var cards by mutableStateOf(listOf(stepping("a", "写着", 2)))
        showCards { cards }
        change {
            cards = listOf(card("a", TaskColumn.TASK_COLUMN_COMPLETED, "完成", "任务 a", "desktop", version = 9, conclusion = "写好了"))
        }
        compose.mainClock.advanceTimeBy(500)
        change { cards = listOf(stepping("a", "接着改", 20)) }
        compose.mainClock.advanceTimeBy(1_500)
        assertTrue(shows("接着改"))
        assertTrue(!shows("写好了"))
    }

    private fun showLine(line: () -> NowLine) {
        compose.mainClock.autoAdvance = false
        compose.setContent { VelaTheme { NowBar(line = line(), onOpen = {}) } }
        compose.mainClock.advanceTimeBy(1_200)
    }

    @Test
    fun theFinishingFrameGoesStraightToTheConclusion() {
        val other = stepping("b", "别的事", 1)
        var cards by mutableStateOf(listOf(stepping("a", "写着", 2), other))
        showCards { cards }
        change {
            cards = listOf(card("a", TaskColumn.TASK_COLUMN_COMPLETED, "完成", "任务 a", "desktop", version = 9, conclusion = "写好了"), other)
        }
        compose.mainClock.advanceTimeByFrame()
        compose.mainClock.advanceTimeByFrame()
        assertTrue(shows("写好了"))
        assertTrue(!shows("别的事"))
    }

    @Test
    fun runningIsNotTheColourOfWaiting() {
        assertEquals(VelaColors.blue, nowDotColor(NowTone.Working))
        assertEquals(VelaColors.amber, nowDotColor(NowTone.Waiting))
        assertEquals(VelaColors.textTertiary, nowDotColor(NowTone.Stalled))
        assertEquals(VelaColors.green, nowDotColor(NowTone.Done))
        assertEquals(VelaColors.red, nowDotColor(NowTone.Failed))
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
