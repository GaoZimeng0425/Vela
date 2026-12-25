package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.layout.width
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.proto.TaskColumn
import com.gaozimeng.vela.android.proto.TaskHandling
import com.gaozimeng.vela.android.proto.TokenUsage
import com.gaozimeng.vela.android.tasks.TaskState
import com.gaozimeng.vela.android.tasks.actorLabel
import com.gaozimeng.vela.android.ui.now.NowList
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** 卡上写什么、不写什么:内部名不上界面,面板不放用量,说明行窄了折行 */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class TaskCardLinesTest {
    @get:Rule
    val compose = createComposeRule()

    private val running = card("a", TaskColumn.TASK_COLUMN_RUNNING, "进行中", "周报", "rewrite", stepCount = 12)

    @Test
    fun theLineUnderTheTitleWrapsInsteadOfCuttingTheTime() {
        val later = running.toBuilder().setRound(2).setStartedAtMs(1_000).build()
        compose.setContent {
            VelaTheme { TaskCardView(later, now = 3_600_000, onOpen = {}, modifier = Modifier.width(260.dp)) }
        }
        val layouts = mutableListOf<TextLayoutResult>()
        compose
            .onNodeWithText("改写选中文字", substring = true, useUnmergedTree = true)
            .performSemanticsAction(SemanticsActions.GetTextLayoutResult) { it(layouts) }
        assertEquals(2, layouts.single().lineCount)
        assertFalse(layouts.single().isLineEllipsized(1))
    }

    @Test
    fun thePanelLeavesTokenUsageToTheDetail() {
        val used = running.toBuilder().setUsage(TokenUsage.newBuilder().setInput(28_000).setOutput(3_000).setTotal(31_000)).build()
        compose.setContent {
            VelaTheme { NowList(TaskState(cards = listOf(used)), now = 0, onOpenTask = {}, onStopTask = {}, onLoadOlder = {}) }
        }
        compose.onNodeWithText("周报").assertExists()
        compose.onNodeWithText("token", substring = true).assertDoesNotExist()
    }

    @Test
    fun whoHandledItIsSaidInWordsOrNotAtAll() {
        assertEquals("Vela", actorLabel("main"))
        assertEquals("操作电脑", actorLabel("desktop"))
        assertEquals("改写选中文字", actorLabel("rewrite"))
        assertEquals("语音", actorLabel("voice"))
        assertEquals("打字", actorLabel("keyboard"))
        assertEquals("定时", actorLabel("schedule"))
        assertEquals("Webhook", actorLabel("webhook"))
        assertEquals("", actorLabel("board"))
        assertEquals("", actorLabel("worker-tidy"))
    }

    @Test
    fun theHandlingRowNeverShowsTheNodeName() {
        compose.setContent {
            VelaTheme { TaskHandlingRow(TaskHandling.newBuilder().setActor("main").setText("推到「已派」").build()) }
        }
        compose.onNodeWithText("Vela").assertExists()
        compose.onNodeWithText("main").assertDoesNotExist()
    }
}
