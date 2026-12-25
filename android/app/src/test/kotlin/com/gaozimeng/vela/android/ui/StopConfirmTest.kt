package com.gaozimeng.vela.android.ui

import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import com.gaozimeng.vela.android.proto.TaskColumn
import com.gaozimeng.vela.android.tasks.TaskLineage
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
        compose.onNodeWithText("停止这件任务").performClick()
        compose.mainClock.advanceTimeBy(600)
        assertEquals(0, stops)
        compose.onNodeWithText(STOP_FOR_REAL).performClick()
        compose.mainClock.advanceTimeBy(600)
        assertEquals(1, stops)
        compose.onNodeWithText("停止这件任务").assertExists()
    }

    @Test
    fun itTurnsBackAfterTwoSeconds() {
        showDetail()
        compose.onNodeWithText("停止这件任务").performClick()
        compose.mainClock.advanceTimeBy(1_500)
        compose.onNodeWithText(STOP_FOR_REAL).assertExists()
        compose.mainClock.advanceTimeBy(1_500)
        compose.onNodeWithText(STOP_FOR_REAL).assertDoesNotExist()
        compose.onNodeWithText("停止这件任务").assertExists()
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
    fun theBoardCardAsksToo() {
        val kinship = TaskLineage(listOf(running)).kinship(running)
        compose.setContent {
            VelaTheme { TaskCardView(card = running, now = 0, onOpen = {}, onStop = { stops += 1 }, kinship = kinship) }
        }
        compose.mainClock.autoAdvance = false
        compose.onNodeWithContentDescription(kinship.stopHint).performClick()
        compose.mainClock.advanceTimeBy(600)
        assertEquals(0, stops)
        compose.onNodeWithText(STOP_FOR_REAL).performClick()
        compose.mainClock.advanceTimeBy(100)
        assertEquals(1, stops)
    }
}
