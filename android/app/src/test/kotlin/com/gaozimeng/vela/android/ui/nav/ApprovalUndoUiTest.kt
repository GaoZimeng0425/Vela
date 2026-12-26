package com.gaozimeng.vela.android.ui.nav

import android.os.Looper
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import com.gaozimeng.vela.android.VelaApp
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import java.time.Duration

/** 点「允许」后卡收成「已允许 · 撤回」:撤回放回来,3 秒到了才发 */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class ApprovalUndoUiTest {
    @get:Rule
    val compose = createComposeRule()

    private val app = VelaAppFixture(holdMs = 3_000)

    private fun allowOnStatusPage() {
        compose.setContent {
            VelaTheme {
                VelaApp(model = app.model, chat = app.chat, tasks = app.tasks, commands = app.commands, approvals = app.approvals)
            }
        }
        app.model.openStatus()
        compose.waitForIdle()
        app.ask(request("r1", command = "ls"))
        compose.waitForIdle()
        compose.mainClock.advanceTimeBy(1_000)
        compose.onNodeWithText("允许").performClick()
        compose.waitForIdle()
    }

    @Test
    fun undoBringsTheCardBackAndNothingGoesOut() {
        allowOnStatusPage()
        compose.onNodeWithText("已允许").assertIsDisplayed()
        compose.onNodeWithText("允许").assertDoesNotExist()

        compose.onNodeWithText("撤回").performClick()
        compose.waitForIdle()
        compose.onNodeWithText("允许").assertIsDisplayed()
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(5))
        assertEquals(emptyList<Any>(), app.answerer.answers)
    }

    @Test
    fun itIsSentWhenTheThreeSecondsAreUp() {
        allowOnStatusPage()
        assertEquals(emptyList<Any>(), app.answerer.answers)

        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(4))
        compose.waitForIdle()

        assertEquals(listOf("r1" to ApprovalDecision.APPROVAL_DECISION_ALLOW), app.answerer.answers)
        compose.onNodeWithText("撤回").assertDoesNotExist()
    }
}
