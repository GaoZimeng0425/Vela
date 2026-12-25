package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onFirst
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTouchInput
import com.gaozimeng.vela.android.approvals.ApprovalState
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.ApprovalRequest
import com.gaozimeng.vela.android.ui.components.BottomPanel
import com.gaozimeng.vela.android.ui.nav.request
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** 答放行不能误点:卡刚出现、刚被挪了位、按住时换了一张,这一下都不算 */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class ApprovalSettleTest {
    @get:Rule
    val compose = createComposeRule()

    private val answers = mutableListOf<Pair<String, ApprovalDecision>>()
    private var state by mutableStateOf(ApprovalState())
    private var onCard by mutableStateOf(request("r1", task = "t"))
    private var risen by mutableFloatStateOf(1f)

    private val allowed = ApprovalDecision.APPROVAL_DECISION_ALLOW

    /** 对话页与底部面板那一叠,钉在底:来新卡时原来那张往上让 */
    private fun showStack(vararg pending: ApprovalRequest) {
        state = ApprovalState(pending = pending.toList())
        show {
            ApprovalStack(
                state = state,
                answeringIds = emptySet(),
                onAnswer = { id, decision -> answers += id to decision },
                onDismissNotice = {},
            )
        }
    }

    /** 看板与详情上的放行条;[next] 是答完之后同一件任务接着挂出来的那张 */
    private fun showBar(next: ApprovalRequest? = null) =
        show {
            val request = onCard
            TaskApprovalBar(
                request = request,
                now = 0,
                onAnswer = {
                    answers += request.requestId to it
                    if (next != null) onCard = next
                },
            )
        }

    private fun show(content: @androidx.compose.runtime.Composable () -> Unit) {
        compose.mainClock.autoAdvance = false
        compose.setContent {
            VelaTheme { Box(Modifier.fillMaxSize(), contentAlignment = Alignment.BottomCenter) { content() } }
        }
        compose.mainClock.advanceTimeBy(FRAMES)
    }

    private fun change(step: () -> Unit) {
        compose.runOnUiThread(step)
        compose.waitForIdle()
        compose.mainClock.advanceTimeBy(FRAMES)
    }

    private fun settle() = compose.mainClock.advanceTimeBy(SETTLED)

    @Test
    fun aCardThatJustAppearedDoesNotCount() {
        showStack(request("r1"))
        compose.onNodeWithText("放行").performClick()
        compose.onNodeWithText("拒绝").performClick()
        assertEquals(emptyList<Any>(), answers)

        settle()
        compose.onNodeWithText("放行").performClick()
        assertEquals(listOf("r1" to allowed), answers)
    }

    @Test
    fun aCardPushedAsideWaitsAgain() {
        showStack(request("r1"))
        settle()
        change { state = ApprovalState(pending = listOf(request("r1"), request("r2"))) }
        compose.mainClock.advanceTimeBy(100)
        compose.onAllNodesWithText("放行").onFirst().performClick()
        assertEquals(emptyList<Any>(), answers)

        settle()
        compose.onAllNodesWithText("放行").onFirst().performClick()
        assertEquals(listOf("r1" to allowed), answers)
    }

    @Test
    fun aPanelStillRisingWaitsToo() {
        risen = 0.7f
        show {
            BottomPanel(risen = { risen }) {
                ApprovalActions(request = request("r1"), moreOpen = false, enabled = true, onAnswer = { answers += "r1" to it })
            }
        }
        settle()
        change { risen = 1f }
        compose.onNodeWithText("放行").performClick()
        assertEquals(emptyList<Any>(), answers)

        settle()
        compose.onNodeWithText("放行").performClick()
        assertEquals(listOf("r1" to allowed), answers)
    }

    @Test
    fun alwaysAllowWaitsAfterItUnfolds() {
        showStack(request("r1", scope = "以后都放行"))
        settle()
        compose.onNodeWithContentDescription("更多选择").performClick()
        compose.mainClock.advanceTimeBy(150)
        compose.onNodeWithText("始终允许").performClick()
        assertEquals(emptyList<Any>(), answers)

        settle()
        compose.onNodeWithText("始终允许").performClick()
        assertEquals(listOf("r1" to ApprovalDecision.APPROVAL_DECISION_ALWAYS), answers)
    }

    @Test
    fun aPressThatBeganTooEarlyDoesNotCount() {
        showStack(request("r1"))
        compose.onNodeWithText("放行").performTouchInput { down(center) }
        settle()
        compose.onNodeWithText("放行").performTouchInput { up() }
        assertEquals(emptyList<Any>(), answers)
    }

    @Test
    fun aSecondTapDoesNotAnswerTheNextOne() {
        showBar(next = request("r2", task = "t"))
        settle()
        compose.onNodeWithText("放行").performClick()
        compose.mainClock.advanceTimeBy(FRAMES)
        compose.onNodeWithText("放行").performClick()
        assertEquals(listOf("r1" to allowed), answers)
    }

    @Test
    fun lettingGoAfterTheCardChangedDoesNotCount() {
        showBar()
        settle()
        compose.onNodeWithText("放行").performTouchInput { down(center) }
        change { onCard = request("r2", task = "t") }
        settle()
        compose.onNodeWithText("放行").performTouchInput { up() }
        assertEquals(emptyList<Any>(), answers)
    }

    /** 读屏的双击不经过触摸:停稳了照样答得了 */
    @Test
    fun theScreenReaderCanStillAnswer() {
        showBar()
        settle()
        compose.onNodeWithText("放行").performSemanticsAction(SemanticsActions.OnClick)
        assertEquals(listOf("r1" to allowed), answers)
    }

    private companion object {
        const val FRAMES = 48L
        const val SETTLED = 1_000L
    }
}
