package com.gaozimeng.vela.android.ui

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.hasScrollAction
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performScrollToNode
import androidx.compose.ui.test.performSemanticsAction
import com.gaozimeng.vela.android.proto.TaskCard
import com.gaozimeng.vela.android.proto.TaskColumn
import com.gaozimeng.vela.android.tasks.TaskLineage
import com.gaozimeng.vela.android.tasks.TaskState
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** 谁派了谁的几处交互:从一件详情点进另一件、停止键等回应时的样子与读屏 */
@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class TaskKinshipUiTest {
    @get:Rule
    val compose = createComposeRule()

    private fun related(
        id: String,
        column: TaskColumn = TaskColumn.TASK_COLUMN_RUNNING,
        by: String = "p",
        steps: Int = 0,
    ): TaskCard {
        val builder = card(id, column, "进行中", "下级 $id", "desktop", stepCount = steps).toBuilder().setDispatchedBy(by)
        repeat(steps) { builder.addSteps(step(it + 1L, "run_script", "终端", "第 ${it + 1} 步")) }
        return builder.build()
    }

    private fun parent(column: TaskColumn = TaskColumn.TASK_COLUMN_RUNNING): TaskCard =
        card("p", column, "进行中", "上级那件", "desktop")

    @Test
    @Config(qualifiers = "w360dp-h400dp-port-xhdpi")
    fun openingAChildStartsAtItsTop() {
        val children = (1..8).map { related("c$it", steps = 20) }
        val state = TaskState(cards = listOf(parent()) + children)
        var taskId by mutableStateOf("p")
        compose.setContent {
            VelaTheme { TaskDetailScreen(model = seededTasks(state), taskId = taskId, onOpenTask = { taskId = it }) }
        }

        compose.onNode(hasScrollAction()).performScrollToNode(hasText("下级 c8"))
        // 取不到整份的那句提示浮在列表下沿、底下那排按钮之上,正好压着这一行:走语义点击
        compose.onNodeWithText("下级 c8").performSemanticsAction(SemanticsActions.OnClick)

        // 新页从顶上开始:最上面是「现在」这一步
        compose.onNodeWithText("现在").assertIsDisplayed()
    }

    @Test
    fun stopButtonsAreDisabledWhileStopping() {
        val done = parent(TaskColumn.TASK_COLUMN_FAILED)
        val kinship = TaskLineage(listOf(done, related("a"), related("b"))).kinship(done)
        compose.setContent {
            VelaTheme {
                TaskDetailList(
                    card = done,
                    now = 0,
                    loadedFull = true,
                    loadFailed = false,
                    pendingApproval = null,
                    onAnswerApproval = null,
                    onStop = {},
                    onOpenStep = {},
                    kinship = kinship,
                    stopping = true,
                )
            }
        }

        compose.onNodeWithText("停止这 2 件…").assertIsNotEnabled()
    }

    @Test
    fun cardStopIconSaysHowManyItStops() {
        val running = parent()
        val kinship = TaskLineage(listOf(running, related("a"), related("b"))).kinship(running)
        compose.setContent {
            VelaTheme { TaskCardView(card = running, now = 0, onOpen = {}, onStop = {}, kinship = kinship, stopping = true) }
        }

        compose.onNodeWithContentDescription("停止这件任务和它派出的 2 件", substring = true, useUnmergedTree = true).assertExists()
    }
}
