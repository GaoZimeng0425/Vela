package com.gaozimeng.vela.android.ui

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.height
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
import org.robolectric.annotation.GraphicsMode

/** 放行卡:长命令不顶走按钮、几粒按钮的次序与范围说明、放不下换行、答了就不能再点 */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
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
    fun theFourChoicesReadInTheOrderOfTheMac() {
        state = ApprovalState(pending = listOf(request("r1", scope = ALWAYS_SCOPE, conversation = CONVERSATION_SCOPE)))
        show()
        val spots = LABELS.map { compose.onNodeWithText(it).getUnclippedBoundsInRoot() }
        spots.zipWithNext().forEach { (before, after) ->
            val sameRow = before.top == after.top && before.left < after.left
            assertTrue("次序乱了:$spots", sameRow || before.bottom <= after.top)
        }
        compose.onNodeWithText(ALWAYS_SCOPE).assertIsDisplayed()
        compose.onNodeWithText(CONVERSATION_SCOPE).assertIsDisplayed()
    }

    @Test
    fun eachChoiceSendsItsOwnDecision() {
        state = ApprovalState(pending = listOf(request("r1", scope = ALWAYS_SCOPE, conversation = CONVERSATION_SCOPE)))
        show()
        compose.mainClock.advanceTimeBy(SETTLED)
        LABELS.forEach { compose.onNodeWithText(it).performClick() }
        assertEquals(
            listOf(
                ApprovalDecision.APPROVAL_DECISION_DENY,
                ApprovalDecision.APPROVAL_DECISION_ALWAYS,
                ApprovalDecision.APPROVAL_DECISION_ALLOW_CONVERSATION,
                ApprovalDecision.APPROVAL_DECISION_ALLOW,
            ),
            answers.map { it.second },
        )
    }

    @Test
    fun aCardAskedOnlyOnceHasNoPlainAllow() {
        state =
            ApprovalState(
                pending = listOf(request("r1", scope = ALWAYS_SCOPE, conversation = CONVERSATION_SCOPE, once = false)),
            )
        show()
        compose.onNodeWithText("放行").assertDoesNotExist()
        compose.onNodeWithText("本次一直同意").assertIsDisplayed()
        compose.onNodeWithText("始终允许").assertIsDisplayed()
        compose.onNodeWithText("拒绝").assertIsDisplayed()
    }

    @Test
    fun anOlderMacGivesOnlyDenyAndAllow() {
        state = ApprovalState(pending = listOf(request("r1")))
        show()
        compose.onNodeWithText("始终允许").assertDoesNotExist()
        compose.onNodeWithText("本次一直同意").assertDoesNotExist()
        compose.onNodeWithText("放行").assertIsDisplayed()
    }

    @Test
    @Config(qualifiers = "w320dp-h760dp-port-xhdpi", fontScale = 1.3f)
    fun labelsStayWholeOnANarrowPhone() = assertEveryLabelOnOneLine()

    @Test
    @Config(qualifiers = "w360dp-h760dp-port-xhdpi", fontScale = 1.5f)
    fun labelsStayWholeWithLargeText() = assertEveryLabelOnOneLine()

    @Test
    @Config(qualifiers = "w411dp-h891dp-port-xhdpi", fontScale = 2f)
    fun labelsStayWholeWithTheLargestText() = assertEveryLabelOnOneLine()

    /** 半行放不下最长的那个标签就一粒一行:每个标签仍是一行字,触控高度不缩 */
    private fun assertEveryLabelOnOneLine() {
        state = ApprovalState(pending = listOf(request("r1", scope = ALWAYS_SCOPE, conversation = CONVERSATION_SCOPE)))
        show()
        LABELS.forEach { label ->
            val layouts = mutableListOf<TextLayoutResult>()
            compose
                .onNodeWithText(label, useUnmergedTree = true)
                .performSemanticsAction(SemanticsActions.GetTextLayoutResult) { it(layouts) }
            assertEquals("「$label」折行了", 1, layouts.single().lineCount)
            assertTrue(compose.onNodeWithText(label).getUnclippedBoundsInRoot().height >= 48.dp)
        }
    }

    /** 范围说明在命令上方,按钮挨着命令:滚到看得见按钮时命令还在眼前 */
    @Test
    fun theScopesSitAboveTheCommandAndTheButtonsFollowIt() {
        state = ApprovalState(pending = listOf(request("r1", command = "echo 1", conversation = CONVERSATION_SCOPE)))
        show()
        val scope = compose.onNodeWithText(CONVERSATION_SCOPE).getUnclippedBoundsInRoot()
        val command = compose.onNodeWithText("echo 1").getUnclippedBoundsInRoot()
        val deny = compose.onNodeWithText("拒绝").getUnclippedBoundsInRoot()
        assertTrue("范围说明应在命令上方", scope.bottom <= command.top)
        assertTrue("按钮应紧挨着命令:${deny.top - command.bottom}", deny.top - command.bottom < 32.dp)
    }

    /** 没有命令的卡:先读到问的话,再读范围说明,然后是按钮 */
    @Test
    fun withoutACommandTheQuestionComesBeforeTheScopes() {
        state = ApprovalState(pending = listOf(request("r1", command = "", conversation = CONVERSATION_SCOPE)))
        show()
        val question = compose.onNodeWithText(state.pending.single().question).getUnclippedBoundsInRoot()
        val scope = compose.onNodeWithText(CONVERSATION_SCOPE).getUnclippedBoundsInRoot()
        val deny = compose.onNodeWithText("拒绝").getUnclippedBoundsInRoot()
        assertTrue("问话应在范围说明上方", question.bottom <= scope.top)
        assertTrue("范围说明应在按钮上方", scope.bottom <= deny.top)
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
        const val ALWAYS_SCOPE = "以后在下载目录里跑同样的命令,都不再问"
        const val CONVERSATION_SCOPE = "这场对话里跑普通命令不再问"
        val LABELS = listOf("拒绝", "始终允许", "本次一直同意", "放行")

        /** 等按钮停稳:刚出现、刚挪位的那一小会儿点了不算 */
        const val SETTLED = 1_000L
    }
}
