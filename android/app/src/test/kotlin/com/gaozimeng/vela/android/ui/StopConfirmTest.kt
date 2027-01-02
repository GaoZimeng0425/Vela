package com.gaozimeng.vela.android.ui

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithContentDescription
import androidx.compose.ui.test.onFirst
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import com.gaozimeng.vela.android.proto.TaskColumn
import com.gaozimeng.vela.android.tasks.TaskLineage
import com.gaozimeng.vela.android.tasks.TaskState
import com.gaozimeng.vela.android.ui.now.NowList
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** 停下任务要点两下:第一下就地变成「真的停掉」,两秒没再点变回去 */
@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class StopConfirmTest {
    @get:Rule
    val compose = createComposeRule()

    private val running = card("p", TaskColumn.TASK_COLUMN_RUNNING, "进行中", "整理下载目录", "desktop")
    private var stops = 0

    private fun showDetail() {
        compose.setContent {
            VelaTheme {
                TaskDetailList(
                    card = running,
                    now = 0,
                    loadedFull = true,
                    loadFailed = false,
                    pendingApproval = null,
                    onAnswerApproval = null,
                    onStop = { stops += 1 },
                    onOpenStep = {},
                )
            }
        }
        compose.mainClock.autoAdvance = false
    }

    @Test
    fun theSecondTapStopsIt() {
        showDetail()
        compose.onNodeWithText("停止…").performClick()
        compose.mainClock.advanceTimeBy(600)
        assertEquals(0, stops)
        compose.onNodeWithText(STOP_FOR_REAL).performClick()
        compose.mainClock.advanceTimeBy(600)
        assertEquals(1, stops)
        compose.onNodeWithText("停止…").assertExists()
    }

    @Test
    fun itTurnsBackAfterTwoSeconds() {
        showDetail()
        compose.onNodeWithText("停止…").performClick()
        compose.mainClock.advanceTimeBy(1_500)
        compose.onNodeWithText(STOP_FOR_REAL).assertExists()
        compose.mainClock.advanceTimeBy(1_500)
        compose.onNodeWithText(STOP_FOR_REAL).assertDoesNotExist()
        compose.onNodeWithText("停止…").assertExists()
        assertEquals(0, stops)
    }

    @Test
    fun aNervousDoubleTapDoesNotStopIt() {
        val step = TwoStep()
        assertEquals(false, step.press())
        assertEquals(true, step.armed)
        assertEquals(false, step.press())
        assertEquals(true, step.armed)
    }

    @Test
    fun theSecondStepStaysWithItsOwnTask() {
        val a = card("a", TaskColumn.TASK_COLUMN_RUNNING, "进行中", "任务 a", "desktop")
        val b = card("b", TaskColumn.TASK_COLUMN_RUNNING, "进行中", "任务 b", "desktop")
        var cards by mutableStateOf(listOf(a, b))
        val stopped = mutableListOf<String>()
        compose.setContent {
            VelaTheme {
                NowList(
                    state = TaskState(cards = cards),
                    now = 0,
                    onOpenTask = {},
                    onStopTask = { stopped += it },
                    onLoadOlder = {},
                )
            }
        }
        compose.mainClock.autoAdvance = false
        compose.onAllNodesWithContentDescription("停止这件任务", substring = true).onFirst().performClick()
        compose.mainClock.advanceTimeBy(600)
        compose.onNodeWithText(STOP_FOR_REAL).assertExists()

        // a 自己结束了,b 挪到它的位置上
        compose.runOnUiThread { cards = listOf(b) }
        compose.waitForIdle()
        compose.mainClock.advanceTimeBy(300)
        compose.onNodeWithText(STOP_FOR_REAL).assertDoesNotExist()
        assertEquals(emptyList<String>(), stopped)
    }

    @Test
    fun anotherTasksDetailStartsFromTheFirstStep() {
        var shown by mutableStateOf(running)
        compose.setContent {
            VelaTheme {
                TaskDetailList(
                    card = shown,
                    now = 0,
                    loadedFull = true,
                    loadFailed = false,
                    pendingApproval = null,
                    onAnswerApproval = null,
                    onStop = { stops += 1 },
                    onOpenStep = {},
                )
            }
        }
        compose.mainClock.autoAdvance = false
        compose.onNodeWithText("停止…").performClick()
        compose.mainClock.advanceTimeBy(600)
        compose.runOnUiThread { shown = card("q", TaskColumn.TASK_COLUMN_RUNNING, "进行中", "另一件", "desktop") }
        compose.waitForIdle()
        compose.mainClock.advanceTimeBy(300)
        compose.onNodeWithText(STOP_FOR_REAL).assertDoesNotExist()
    }

    @Test
    fun theBoardCardAsksToo() {
        val kinship = TaskLineage(listOf(running)).kinship(running)
        compose.setContent {
            VelaTheme { TaskCardView(card = running, now = 0, onOpen = {}, onStop = { stops += 1 }, kinship = kinship) }
        }
        compose.mainClock.autoAdvance = false
        compose.onNodeWithContentDescription(kinship.stopHint, substring = true).performClick()
        compose.mainClock.advanceTimeBy(600)
        assertEquals(0, stops)
        compose.onNodeWithText(STOP_FOR_REAL).performClick()
        compose.mainClock.advanceTimeBy(100)
        assertEquals(1, stops)
    }
}
