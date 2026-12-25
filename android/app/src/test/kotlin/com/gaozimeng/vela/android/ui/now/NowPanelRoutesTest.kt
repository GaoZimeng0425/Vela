package com.gaozimeng.vela.android.ui.now

import androidx.activity.ComponentActivity
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.assertIsNotFocused
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipeDown
import androidx.compose.ui.test.swipeUp
import com.gaozimeng.vela.android.Page
import com.gaozimeng.vela.android.VelaApp
import com.gaozimeng.vela.android.proto.TaskColumn
import com.gaozimeng.vela.android.tasks.TaskState
import com.gaozimeng.vela.android.ui.card
import com.gaozimeng.vela.android.ui.nav.VelaAppFixture
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** 「现在」面板:点条、往上拖条、菜单的「任务」都打开它;返回键与往下拖收起;进详情回来还在 */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class NowPanelRoutesTest {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    private val tasks =
        TaskState(cards = listOf(card("a", TaskColumn.TASK_COLUMN_RUNNING, "进行中", "整理下载目录", "desktop")))

    private fun show(app: VelaAppFixture = VelaAppFixture(tasks = tasks)): VelaAppFixture {
        compose.setContent {
            VelaTheme {
                VelaApp(app.model, app.chat, app.tasks, app.commands, app.approvals)
            }
        }
        compose.waitForIdle()
        return app
    }

    private fun back() {
        compose.runOnUiThread { compose.activity.onBackPressedDispatcher.onBackPressed() }
        compose.waitForIdle()
    }

    private val panel get() = compose.onNodeWithTag("now-panel")

    @Test
    fun tappingTheBarOpensItAndBackCloses() {
        val app = show()
        panel.assertDoesNotExist()
        compose.onNodeWithTag("now-bar").performClick()
        compose.waitForIdle()
        panel.assertIsDisplayed()
        assertTrue(app.model.page.value is Page.Board)
        back()
        panel.assertDoesNotExist()
        assertTrue(app.model.page.value is Page.Chat)
    }

    @Test
    fun draggingTheBarUpOpensAndDraggingTheTopDownCloses() {
        show()
        compose.onNodeWithTag("now-bar").performTouchInput { swipeUp(startY = centerY, endY = centerY - 800f, durationMillis = 100) }
        compose.waitForIdle()
        panel.assertIsDisplayed()
        compose.onNodeWithTag("now-grab").performTouchInput { swipeDown(startY = centerY, endY = centerY + 1_000f, durationMillis = 100) }
        compose.waitForIdle()
        panel.assertDoesNotExist()
    }

    @Test
    fun aTaskOpensItsDetailAndBackReturnsToThePanelWithTheDraftKept() {
        show()
        compose.onNodeWithTag("composer-field").performTextInput("半句话")
        compose.onNodeWithTag("now-bar").performClick()
        compose.waitForIdle()
        compose.onNodeWithContentDescription("停止这件任务").assertIsDisplayed()
        compose.onNodeWithText("整理下载目录").performClick()
        compose.waitForIdle()
        back()
        panel.assertIsDisplayed()
        back()
        compose.onNodeWithText("半句话").assertIsDisplayed()
    }

    @Test
    fun draggingTheBarPutsTheKeyboardAway() {
        show()
        compose.onNodeWithTag("composer-field").performClick()
        compose.waitForIdle()
        compose.onNodeWithTag("composer-field").assertIsFocused()
        compose.onNodeWithTag("now-bar").performTouchInput {
            down(center)
            moveBy(Offset(0f, -200f))
        }
        compose.waitForIdle()
        compose.onNodeWithTag("composer-field", useUnmergedTree = true).assertIsNotFocused()
    }

    @Test
    fun theDimStopsTakingTapsAsSoonAsItStartsClosing() {
        val app = show()
        compose.onNodeWithTag("now-bar").performClick()
        compose.waitForIdle()
        compose.mainClock.autoAdvance = false
        compose.runOnUiThread { app.model.closeBoard() }
        compose.waitForIdle()
        compose.mainClock.advanceTimeBy(50)
        panel.assertExists()
        compose.onNodeWithContentDescription("收起").assertDoesNotExist()
    }

    @Test
    fun theMenuOpensItWhenTheBarIsHidden() {
        val done = card("d", TaskColumn.TASK_COLUMN_COMPLETED, "完成", "订会议室", "desktop")
        show(VelaAppFixture(tasks = TaskState(cards = listOf(done))))
        compose.onNodeWithTag("now-bar").assertDoesNotExist()
        compose.onNodeWithContentDescription("菜单").performClick()
        compose.waitForIdle()
        compose.onNodeWithText("任务").performClick()
        compose.waitForIdle()
        panel.assertIsDisplayed()
        compose.onNodeWithText("刚做完").assertIsDisplayed()
        assertTrue(compose.onAllNodesWithText("订会议室").fetchSemanticsNodes().isNotEmpty())
    }
}
