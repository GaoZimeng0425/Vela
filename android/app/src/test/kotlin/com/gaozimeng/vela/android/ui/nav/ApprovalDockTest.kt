package com.gaozimeng.vela.android.ui.nav

import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.test.assertCountEquals
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.hasAnyAncestor
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTouchInput
import com.gaozimeng.vela.android.VelaApp
import com.gaozimeng.vela.android.approvals.ApprovalState
import com.gaozimeng.vela.android.net.ApprovalStream
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.TaskColumn
import com.gaozimeng.vela.android.tasks.TaskState
import com.gaozimeng.vela.android.ui.card
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import kotlin.math.roundToInt

/** 放行到哪一页都看得见、答得了:对话页以外的页上从底部升起,挂在自己那张任务卡上的不重复出 */
// 用真的图形:面板只有上面两角是圆的,这种轮廓的点中与否要靠路径运算,默认的替身算不出来
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class ApprovalDockTest {
    @get:Rule
    val compose = createComposeRule()

    private fun show(app: VelaAppFixture) {
        compose.setContent {
            VelaTheme {
                VelaApp(
                    model = app.model,
                    chat = app.chat,
                    tasks = app.tasks,
                    commands = app.commands,
                    approvals = app.approvals,
                )
            }
        }
        compose.waitForIdle()
    }

    private val board =
        TaskState(cards = listOf(card("t1", TaskColumn.TASK_COLUMN_AWAITING_APPROVAL, "等放行", "清理下载目录", "desktop")))

    @Test
    fun theStatusPageOffersTheAnswer() {
        val app = VelaAppFixture()
        show(app)
        app.model.openStatus()
        compose.waitForIdle()
        app.ask(request("r1"))
        compose.waitForIdle()

        compose.onNodeWithTag(DOCK).assertIsDisplayed()
        compose.mainClock.advanceTimeBy(SETTLED)
        compose.onNodeWithText("允许").performClick()
        compose.waitForIdle()
        assertEquals(listOf("r1" to ApprovalDecision.APPROVAL_DECISION_ALLOW), app.answerer.answers)

        app.answerer.state.value = ApprovalState()
        compose.waitForIdle()
        compose.onNodeWithTag(DOCK).assertDoesNotExist()
    }

    @Test
    fun theConversationsAndScanPagesOfferItToo() {
        val app = VelaAppFixture()
        show(app)
        app.ask(request("r1"))
        app.model.openConversations()
        compose.waitForIdle()
        compose.onNodeWithTag(DOCK).assertIsDisplayed()

        app.model.closeConversations()
        compose.waitForIdle()
        compose.onNodeWithTag(DOCK).assertDoesNotExist()

        app.model.openStatus()
        app.model.openScanner()
        compose.waitForIdle()
        compose.onNodeWithTag(DOCK).assertIsDisplayed()
    }

    @Test
    fun theBoardDoesNotRepeatACardsOwnApproval() {
        val app = VelaAppFixture(tasks = board)
        show(app)
        app.model.openBoard()
        app.ask(request("r1", task = "t1"))
        compose.waitForIdle()
        compose.onNodeWithTag(DOCK).assertDoesNotExist()
        compose.onAllNodesWithText("允许").assertCountEquals(1)

        // 不属于看板上任何任务的那种,面板的「等你」里摆着,底部也不出
        app.ask(request("r1", task = "t1"), request("r2", task = "", question = "另一件事,可以吗?"))
        compose.waitForIdle()
        compose.onNodeWithTag(DOCK).assertDoesNotExist()
        compose.onAllNodesWithText("另一件事,可以吗?").assertCountEquals(1)
        compose.onAllNodesWithText("要跑一条命令,可以吗?").assertCountEquals(1)
    }

    @Test
    fun anotherTasksDetailOffersIt() {
        val app = VelaAppFixture(tasks = board)
        show(app)
        app.model.openTask("t1")
        app.ask(request("r9", task = "别的任务"))
        compose.waitForIdle()
        compose.onNodeWithTag(DOCK).assertIsDisplayed()

        app.ask(request("r1", task = "t1"))
        compose.waitForIdle()
        compose.onNodeWithTag(DOCK).assertDoesNotExist()
        compose.onNodeWithText("允许").assertExists()
    }

    @Test
    fun anAnswerThatDidNotArriveSaysSoHere() {
        val app = VelaAppFixture()
        app.answerer.outcome = ApprovalStream.AnswerOutcome.Failed
        show(app)
        app.model.openStatus()
        app.ask(request("r1"))
        compose.waitForIdle()
        compose.mainClock.advanceTimeBy(SETTLED)
        compose.onNodeWithText("拒绝").performClick()
        compose.waitForIdle()
        compose.onNode(hasText("没答上,请再试一次") and hasAnyAncestor(hasTestTag(DOCK))).assertIsDisplayed()
    }

    /** 面板升起来的一路上逐帧点「允许」:最后一次挪动过后 0.3 秒,才有第一下算数 */
    @Test
    fun tapsWhileThePanelRisesDoNotCount() {
        val app = VelaAppFixture()
        show(app)
        app.model.openStatus()
        compose.waitForIdle()
        compose.mainClock.autoAdvance = false
        app.ask(request("r1"))
        compose.waitForIdle()

        val button = compose.onNodeWithText("允许")
        var top = Float.NaN
        var movedAt = 0L
        var moves = 0
        // 上限三秒:到点还没有一下算数就是坏了
        val deadline = compose.mainClock.currentTime + 3_000
        while (app.answerer.answers.isEmpty() && compose.mainClock.currentTime < deadline) {
            compose.mainClock.advanceTimeByFrame()
            if (compose.onAllNodesWithText("允许").fetchSemanticsNodes().isEmpty()) continue
            val now = button.fetchSemanticsNode().positionInRoot.y.roundToInt().toFloat()
            if (now != top) {
                top = now
                movedAt = compose.mainClock.currentTime
                moves += 1
            }
            button.performClick()
        }

        val waited = compose.mainClock.currentTime - movedAt
        assertTrue("面板没有动起来,只看到 $moves 个位置", moves > 5)
        assertEquals(listOf("r1" to ApprovalDecision.APPROVAL_DECISION_ALLOW), app.answerer.answers)
        assertTrue("停下才 $waited 毫秒就算数了", waited >= 290)
    }

    @Test
    fun anApprovalThatMovedToItsOwnCardEndsThere() {
        val app = VelaAppFixture(tasks = board)
        show(app)
        app.model.openStatus()
        app.ask(request("r1", task = "t1"))
        compose.waitForIdle()
        compose.onNodeWithTag(DOCK).assertIsDisplayed()

        app.model.closeStatus()
        app.model.openBoard()
        compose.waitForIdle()
        compose.onNodeWithTag(DOCK).assertDoesNotExist()

        app.end("r1", task = "t1", text = "已允许")
        compose.waitForIdle()
        compose.onNodeWithTag(DOCK).assertDoesNotExist()
    }

    @Test
    fun pullingTheDockDownGivesALittleAndSpringsBackUnanswered() {
        val app = VelaAppFixture()
        show(app)
        app.model.openStatus()
        app.ask(request("r1"))
        compose.waitForIdle()
        compose.mainClock.advanceTimeBy(SETTLED)

        fun top() = compose.onNodeWithText("允许").fetchSemanticsNode().boundsInRoot.top
        val rest = top()
        compose.onNodeWithText("允许").performTouchInput {
            down(center)
            repeat(20) { moveBy(Offset(0f, 20f)) }
        }
        compose.waitForIdle()
        val pulled = top() - rest
        assertTrue("挪了 $pulled", pulled > 10f && pulled <= 96f)

        compose.onRoot().performTouchInput { up() }
        compose.waitForIdle()

        assertEquals(rest, top(), 1f)
        compose.onNodeWithTag(DOCK).assertIsDisplayed()
        assertEquals(emptyList<Pair<String, ApprovalDecision>>(), app.answerer.answers)
    }

    @Test
    fun theChatPageKeepsItsOwnStack() {
        val app = VelaAppFixture()
        show(app)
        app.ask(request("r1"))
        compose.waitForIdle()
        compose.onNodeWithTag(DOCK).assertDoesNotExist()
        compose.onNodeWithText("允许").assertIsDisplayed()
    }

    private companion object {
        const val DOCK = "approval-dock"

        /** 等按钮停稳:刚出现、刚挪位的那一小会儿点了不算 */
        const val SETTLED = 1_000L
    }
}
