package com.gaozimeng.vela.android.ui.nav

import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertTextEquals
import androidx.compose.ui.test.hasScrollToIndexAction
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTextInput
import com.gaozimeng.vela.android.VelaApp
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** 切去别的页再回来:对话页一直在底下,打到一半的字、翻到的位置都还在 */
@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class PageKeepingTest {
    @get:Rule
    val compose = createComposeRule()

    private fun show(app: VelaAppFixture) {
        compose.setContent {
            VelaTheme {
                VelaApp(model = app.model, chat = app.chat, tasks = app.tasks, commands = app.commands, approvals = app.approvals)
            }
        }
        compose.waitForIdle()
    }

    @Test
    fun theDraftSurvivesATripToTheBoard() {
        val app = VelaAppFixture(rows = 3)
        show(app)
        compose.onNodeWithTag("composer-field").performTextInput("写到一半的话")

        app.model.openBoard()
        compose.waitForIdle()
        app.model.closeBoard()
        compose.waitForIdle()

        compose.onNodeWithTag("composer-field").assertTextEquals("写到一半的话")
    }

    @Test
    fun theScrollPositionSurvivesATripToTheStatusPage() {
        val app = VelaAppFixture(rows = 80)
        show(app)
        compose.onNodeWithTag("composer-field").assertIsDisplayed()
        scrollBackABit()
        compose.waitForIdle()
        compose.onNodeWithText("第 80 句话").assertDoesNotExist()

        app.model.openStatus()
        compose.waitForIdle()
        app.model.closeStatus()
        compose.waitForIdle()

        compose.onNodeWithText("第 80 句话").assertDoesNotExist()
    }

    /** 往回翻一大截(动作直接发给列表,不走手势) */
    private fun scrollBackABit() {
        compose.onNode(hasScrollToIndexAction()).performSemanticsAction(SemanticsActions.ScrollBy) { it(0f, SCROLL_BACK_PX) }
    }

    private companion object {
        const val SCROLL_BACK_PX = 4_000f
    }
}
