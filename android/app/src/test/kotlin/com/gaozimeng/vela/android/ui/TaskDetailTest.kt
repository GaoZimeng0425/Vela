package com.gaozimeng.vela.android.ui

import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextInput
import com.gaozimeng.vela.android.proto.TaskColumn
import com.gaozimeng.vela.android.proto.TaskStepState
import com.gaozimeng.vela.android.tasks.instantText
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** 任务详情页:最上面是现在这一步,步骤先收成几句;底下停下与捎句话 */
@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class TaskDetailTest {
    @get:Rule
    val compose = createComposeRule()

    private val running =
        card("p", TaskColumn.TASK_COLUMN_RUNNING, "进行中", "整理下载目录。按月分开", "desktop", stepCount = 2)
            .toBuilder()
            .addSteps(step(1, "run_script", "终端", "列出下载目录"))
            .addSteps(step(2, "run_script", "终端", "按月挪进去", TaskStepState.TASK_STEP_STATE_RUNNING))
            .build()
    private val notes = mutableListOf<String>()

    private fun show(
        online: Boolean = true,
        disconnected: Boolean = false,
        loadedFull: Boolean = true,
        card: com.gaozimeng.vela.android.proto.TaskCard = running,
    ) {
        compose.setContent {
            VelaTheme {
                TaskDetailList(
                    card = card,
                    now = 0,
                    loadedFull = loadedFull,
                    loadFailed = false,
                    pendingApproval = null,
                    onAnswerApproval = null,
                    onStop = {},
                    onOpenStep = {},
                    online = online,
                    disconnected = disconnected,
                    onNote = { notes += it },
                )
            }
        }
    }

    @Test
    fun stepsStartAsSentencesAndUnfoldOnTap() {
        show()
        compose.onNodeWithText("终端 按月挪进去").assertExists()
        compose.onNodeWithText("跑了 1 条命令").assertExists()
        compose.onNodeWithText("列出下载目录").assertDoesNotExist()
        compose.onNodeWithText("跑了 1 条命令").performClick()
        compose.onNodeWithText("列出下载目录").assertExists()
    }

    @Test
    fun aNoteGoesToTheMainAgentNamingTheTaskAndSaysSo() {
        show()
        compose.onNodeWithText("捎句话…").performClick()
        compose.onNodeWithTag("note-field").performTextInput("  照片别动  ")
        compose.onNodeWithText("发出").performClick()
        assertEquals(listOf("捎句话:照片别动\n给任务「整理下载目录。按月分开」"), notes)
        compose.onNodeWithText("交给 Vela 了,由它转给这件任务").assertExists()
        compose.onNodeWithTag("note-field").assertDoesNotExist()
    }

    @Test
    fun offlineItSaysTheNoteIsQueued() {
        show(online = false)
        compose.onNodeWithText("捎句话…").performClick()
        compose.onNodeWithTag("note-field").performTextInput("照片别动")
        compose.onNodeWithText("发出").performClick()
        compose.onNodeWithText("连不上,先排着,连上就发").assertExists()
    }

    @Test
    fun tasksThatStartAlikeAreToldApart() {
        val head = "把下载目录里的文件按月份分开归档,图片单独放一个文件夹," // 前 24 个字相同
        fun at(
            tail: String,
            atMs: Long,
        ) = card("x", TaskColumn.TASK_COLUMN_RUNNING, "进行中", head + tail, "desktop", dispatchedAtMs = atMs)
        val first = noteMessage(at("发票除外", 1_766_300_000_000), "好")
        val second = noteMessage(at("合同除外", 1_766_300_000_000), "好")
        assertTrue(first.contains("发票除外") && second.contains("合同除外"))
        assertTrue(noteMessage(at("发票除外", 1_766_300_600_000), "好") != first)
        assertTrue(first.contains("${instantText(1_766_300_000_000)} 派出"))
    }

    @Test
    fun disconnectedItSaysToConnectFirst() {
        show(online = false, disconnected = true)
        compose.onNodeWithText("捎句话…").performClick()
        compose.onNodeWithTag("note-field").performTextInput("照片别动")
        compose.onNodeWithText("发出").performClick()
        compose.onNodeWithText("已断开,点「连上」后发").assertExists()
    }

    @Test
    fun beforeTheWholeCardArrivesTheSentencesSayTheyCoverTheTailOnly() {
        show(loadedFull = false, card = running.toBuilder().setStepCount(26).build())
        compose.onNodeWithText("最近 2 步:").assertExists()
    }

    @Test
    fun nothingTypedSendsNothing() {
        show()
        compose.onNodeWithText("捎句话…").performClick()
        compose.onNodeWithText("发出").performClick()
        assertEquals(emptyList<String>(), notes)
    }

    @Test
    fun aFinishedTaskShowsTheResultAndHasNothingToStop() {
        show(card = card("d", TaskColumn.TASK_COLUMN_COMPLETED, "完成", "订会议室", "desktop", conclusion = "订到了 14:00"))
        compose.onNodeWithText("订到了 14:00").assertExists()
        compose.onNodeWithText("停止…").assertDoesNotExist()
        compose.onNodeWithText("捎句话…").assertExists()
    }
}
