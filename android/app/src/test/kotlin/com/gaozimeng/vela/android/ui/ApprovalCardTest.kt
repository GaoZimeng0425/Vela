package com.gaozimeng.vela.android.ui

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.width
import com.gaozimeng.vela.android.approvals.ApprovalState
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.ui.nav.request
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** 放行卡:长命令不顶走按钮、「始终允许」收在「⋯」里、拒绝与放行两粒一样宽、答了就不能再点 */
@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class ApprovalCardTest {
    @get:Rule
    val compose = createComposeRule()

    private val answers = mutableListOf<Pair<String, ApprovalDecision>>()
    private var state by mutableStateOf(ApprovalState())
    private var answering by mutableStateOf(emptySet<String>())

    private fun show() {
        compose.setContent {
            VelaTheme {
                ApprovalStack(
                    state = state,
                    answeringIds = answering,
                    onAnswer = { id, decision -> answers += id to decision },
                    onDismissNotice = {},
                )
            }
        }
        compose.waitForIdle()
    }

    @Test
    fun aLongCommandLeavesTheButtonsOnScreen() {
        state = ApprovalState(pending = listOf(request("r1", command = (1..80).joinToString("\n") { "echo 第 $it 行" })))
        show()
        compose.onNodeWithText("放行").assertIsDisplayed()
        compose.onNodeWithText("拒绝").assertIsDisplayed()
    }

    @Test
    fun alwaysAllowWaitsBehindTheMoreButton() {
        state = ApprovalState(pending = listOf(request("r1", scope = "以后在下载目录里跑同样的命令,都不再问")))
        show()
        compose.onNodeWithText("始终允许").assertDoesNotExist()

        compose.onNodeWithContentDescription("更多选择").performClick()
        compose.waitForIdle()
        compose.onNodeWithText("以后在下载目录里跑同样的命令,都不再问").assertIsDisplayed()
        compose.mainClock.advanceTimeBy(SETTLED)
        compose.onNodeWithText("始终允许").performClick()
        assertEquals(listOf("r1" to ApprovalDecision.APPROVAL_DECISION_ALWAYS), answers)
    }

    @Test
    fun withoutAScopeThereIsNothingMore() {
        state = ApprovalState(pending = listOf(request("r1")))
        show()
        compose.onNodeWithContentDescription("更多选择").assertDoesNotExist()
    }

    @Test
    fun theTwoChoicesShareTheWidth() {
        state = ApprovalState(pending = listOf(request("r1")))
        show()
        val deny = compose.onNodeWithText("拒绝").getUnclippedBoundsInRoot()
        val allow = compose.onNodeWithText("放行").getUnclippedBoundsInRoot()
        assertEquals(deny.width.value, allow.width.value, 1f)
        assertTrue("按钮只有 ${deny.width} 宽", deny.width > 120.dp)
    }

    @Test
    fun anAnsweredCardCannotBeAnsweredAgain() {
        state = ApprovalState(pending = listOf(request("r1")))
        answering = setOf("r1")
        show()
        compose.onNodeWithText("放行").assertIsNotEnabled()
        compose.onNodeWithText("拒绝").assertIsNotEnabled()
    }

    @Test
    fun aCardThatIsGoneLeavesTheStack() {
        state = ApprovalState(pending = listOf(request("r1", question = "第一问"), request("r2", question = "第二问")))
        show()
        state = ApprovalState(pending = listOf(request("r2", question = "第二问"), request("r3", question = "第三问")))
        compose.waitForIdle()
        compose.onNodeWithText("第一问").assertDoesNotExist()
        compose.onNodeWithText("第二问").assertIsDisplayed()
        compose.onNodeWithText("第三问").assertIsDisplayed()
    }

    private companion object {
        /** 等按钮停稳:刚出现、刚挪位的那一小会儿点了不算 */
        const val SETTLED = 1_000L
    }
}
