package com.gaozimeng.vela.android.ui.nav

import android.view.HapticFeedbackConstants
import android.view.View
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.StateRestorationTester
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import com.gaozimeng.vela.android.VelaApp
import com.gaozimeng.vela.android.net.ApprovalStream
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** 「没答上」震一下:一条提示只震一次,挂着的时候换页、转屏都不再震 */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class ApprovalNoticeHapticTest {
    @get:Rule
    val compose = createComposeRule()

    private val restoration = StateRestorationTester(compose)
    private val app = VelaAppFixture()
    private lateinit var view: View

    @Before
    fun show() {
        restoration.setContent {
            view = LocalView.current
            VelaTheme {
                VelaApp(model = app.model, chat = app.chat, tasks = app.tasks, commands = app.commands, approvals = app.approvals)
            }
        }
        go { app.ask(request("r1")) }
        app.answerer.outcome = ApprovalStream.AnswerOutcome.Failed
    }

    private fun go(step: () -> Unit) {
        compose.runOnUiThread(step)
        compose.waitForIdle()
    }

    /** 从现在起到 [step] 做完,最后震的是哪一种;没震就是记号 [MARK] */
    private fun feltDuring(step: () -> Unit): Int {
        go { view.performHapticFeedback(MARK) }
        go(step)
        return compose.runOnIdle { shadowOf(view).lastHapticFeedbackPerformed() }
    }

    private fun answer() = app.approvals.answer("r1", ApprovalDecision.APPROVAL_DECISION_ALLOW)

    @Test
    fun oneNoticeIsFeltOnceHoweverManyPagesYouVisit() {
        assertEquals(HapticFeedbackConstants.REJECT, feltDuring(::answer))
        compose.onNodeWithText(FAILED).assertIsDisplayed()

        assertEquals("进「连接设备」又震了", MARK, feltDuring(app.model::openStatus))
        compose.onNodeWithText(FAILED).assertIsDisplayed()
        assertEquals("回对话页又震了", MARK, feltDuring(app.model::closeStatus))
        assertEquals("进「会话」又震了", MARK, feltDuring(app.model::openConversations))
    }

    @Test
    fun turningThePhoneIsNotFelt() {
        assertEquals(HapticFeedbackConstants.REJECT, feltDuring(::answer))
        go { view.performHapticFeedback(MARK) }
        restoration.emulateSavedInstanceStateRestore()
        assertEquals(MARK, compose.runOnIdle { shadowOf(view).lastHapticFeedbackPerformed() })
    }

    /** 停在别的页上答的,也震;收掉之后再没答上是另一条,再震 */
    @Test
    fun theNextNoticeIsFeltAgainOnAnyPage() {
        go(app.model::openStatus)
        assertEquals(HapticFeedbackConstants.REJECT, feltDuring(::answer))
        go(app.approvals::dismissNotice)
        assertEquals(HapticFeedbackConstants.REJECT, feltDuring(::answer))
    }

    private companion object {
        const val FAILED = "没答上,请再试一次"
        const val MARK = HapticFeedbackConstants.CLOCK_TICK
    }
}
