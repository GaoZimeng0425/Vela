package com.gaozimeng.vela.android.ui.nav

import android.os.Looper
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import com.gaozimeng.vela.android.VelaApp
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.net.VersionInfo
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.TaskColumn
import com.gaozimeng.vela.android.tasks.TaskState
import com.gaozimeng.vela.android.ui.card
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import com.github.takahirom.roborazzi.captureRoboImage
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import java.time.Duration

/** 放行撤回与「现在」条、面板、任务详情接在一起:卡上出撤回那一行、只出一处,「等你 N」跟着减、撤回又加回来 */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class ApprovalOnCardsTest {
    @get:Rule
    val compose = createComposeRule()

    private val awaiting = card("a", TaskColumn.TASK_COLUMN_AWAITING_APPROVAL, "等放行", "清一圈缓存", "desktop")
    private var cards = listOf(awaiting)
    private val app by lazy { VelaAppFixture(rows = 3, tasks = TaskState(cards = cards), holdMs = 3_000) }

    private fun show() {
        compose.setContent {
            VelaTheme { VelaApp(app.model, app.chat, app.tasks, app.commands, app.approvals) }
        }
        compose.waitForIdle()
        // 连不上时条上只写停在哪一步,不写「等你」
        app.link.state.value = LinkState.Connected("a:1", VersionInfo("0.9.0", "42", "vela.remote.v1", 1), 0, 0)
        app.ask(request("r1", task = "a", command = "rm -rf ~/Library/Caches/Vela"))
        settle()
    }

    private fun settle() {
        compose.waitForIdle()
        compose.mainClock.advanceTimeBy(1_500)
        compose.waitForIdle()
    }

    private fun tap(text: String) {
        compose.onNodeWithText(text).performClick()
        settle()
    }

    private fun shoot(name: String) = compose.onRoot().captureRoboImage("src/test/resources/roborazzi/$name.png")

    @Test
    fun theCountDropsWhileUndoableAndComesBack() {
        show()
        shoot("ChatWithNowBarAndApproval")
        compose.onNodeWithText("等你 1").assertIsDisplayed()

        tap("允许")
        compose.onNodeWithText("等你 1").assertDoesNotExist()
        compose.onNodeWithText("1 件").assertIsDisplayed()

        tap("撤回")
        compose.onNodeWithText("等你 1").assertIsDisplayed()
        assertEquals(emptyList<Any>(), app.answerer.answers)
    }

    @Test
    fun thePanelShowsTheUndoRowOnTheCardAndNowhereElse() {
        show()
        app.model.openBoard()
        settle()

        tap("允许")
        compose.onNodeWithTag("approval-dock").assertDoesNotExist()
        compose.onNodeWithText("已允许").assertIsDisplayed()
        // 留在「等你」那一节原处,只是不再计数
        compose.onNodeWithText("等你").assertIsDisplayed()
        // 撤回的那几秒里徽标不再写「等放行」,和「已允许」不打架
        compose.onNodeWithText("等放行").assertDoesNotExist()
        compose.onNodeWithText("刚允许").assertIsDisplayed()
        shoot("NowPanelAllowedUndoable")

        tap("撤回")
        compose.onNodeWithText("等放行").assertIsDisplayed()
        compose.onNodeWithText("刚允许").assertDoesNotExist()
        compose.onNodeWithText("允许").assertIsDisplayed()
        compose.onNodeWithTag("approval-dock").assertDoesNotExist()
    }

    @Test
    fun theTaskDetailShowsTheUndoRowAndSendsAfterThreeSeconds() {
        show()
        app.model.openTask("a")
        settle()

        tap("允许")
        compose.onNodeWithTag("approval-dock").assertDoesNotExist()
        compose.onNodeWithText("撤回").assertIsDisplayed()
        compose.onNodeWithText("等放行").assertDoesNotExist()
        shoot("TaskDetailAllowedUndoable")

        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(4))
        settle()
        assertEquals(listOf("r1" to ApprovalDecision.APPROVAL_DECISION_ALLOW), app.answerer.answers)
        compose.onNodeWithText("撤回").assertDoesNotExist()
        compose.onNodeWithText("允许").assertDoesNotExist()
    }

    /** 主 Agent 自己在问、不挂在任何任务上的那张:条上一样算数,面板「等你」里看得到,底部不再出一遍 */
    @Test
    fun anApprovalWithoutATaskCountsAndShowsInThePanel() {
        show()
        app.ask(request("r1", task = "a"), request("m", task = "", command = "shutdown -h now"))
        settle()
        compose.onNodeWithText("等你 2").assertIsDisplayed()

        app.model.openBoard()
        settle()
        compose.onNodeWithText("shutdown -h now").assertExists()
        shoot("NowPanelLooseApproval")
        compose.onNodeWithTag("approval-dock").assertDoesNotExist()
    }

    /** 结局先到、任务卡还没挪列的那一小段:下面没有按钮了,徽标不能跳回「等放行」 */
    private fun theBadgeDoesNotComeBack(tapped: String) {
        show()
        app.model.openBoard()
        settle()
        tap(tapped)
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(4))
        settle()

        app.end("r1", "a", "这件事有结果了")
        settle()
        compose.onNodeWithText("等放行").assertDoesNotExist()

        // 结局那句停够了撤掉,卡仍没更新
        app.ask()
        settle()
        compose.onNodeWithText("等放行").assertDoesNotExist()
    }

    @Test
    fun theBadgeDoesNotComeBackAfterAnAllowIsSent() = theBadgeDoesNotComeBack("允许")

    @Test
    fun theBadgeDoesNotComeBackAfterADeny() = theBadgeDoesNotComeBack("拒绝")

    @Test
    fun twoRequestsOnOneTaskCountTheSameOnTheBarAndInThePanel() {
        show()
        app.ask(request("r1", task = "a"), request("r2", task = "a"))
        settle()
        compose.onNodeWithText("等你 2").assertIsDisplayed()

        app.model.openBoard()
        settle()
        compose.onNodeWithText("2").assertIsDisplayed()
    }

    @Test
    fun withNoTasksAtAllTheMainAgentsQuestionIsStillInThePanel() {
        cards = emptyList()
        show()
        app.ask(request("m", task = "", command = "shutdown -h now"))
        settle()
        compose.onNodeWithText("等你 1").assertIsDisplayed()

        app.model.openBoard()
        settle()
        compose.onNodeWithText("等你").assertIsDisplayed()
        tap("允许")
        compose.onNodeWithText("撤回").assertIsDisplayed()
        compose.onNodeWithTag("approval-dock").assertDoesNotExist()
    }
}
