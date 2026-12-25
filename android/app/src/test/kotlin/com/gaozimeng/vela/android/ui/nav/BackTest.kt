package com.gaozimeng.vela.android.ui.nav

import androidx.activity.ComponentActivity
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performTextInput
import com.gaozimeng.vela.android.Page
import com.gaozimeng.vela.android.VelaApp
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

/** 系统的返回键:一页一页退;对话页被盖着时,它自己的返回(收命令弹窗)不来抢 */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class BackTest {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    private val conversationsOpen = mutableStateOf(false)

    private fun show(app: VelaAppFixture) {
        compose.setContent {
            VelaTheme {
                VelaApp(
                    model = app.model,
                    chat = app.chat,
                    tasks = app.tasks,
                    commands = app.commands,
                    approvals = app.approvals,
                    conversationsOpen = conversationsOpen,
                )
            }
        }
        compose.waitForIdle()
    }

    private fun back() {
        compose.runOnUiThread { compose.activity.onBackPressedDispatcher.onBackPressed() }
        compose.waitForIdle()
    }

    private fun go(step: () -> Unit) {
        compose.runOnUiThread(step)
        compose.waitForIdle()
    }

    @Test
    fun relatedTasksComeBackOneByOne() {
        val cards = listOf("a", "b").map { card(it, TaskColumn.TASK_COLUMN_RUNNING, "进行中", "任务 $it", "desktop") }
        val app = VelaAppFixture(tasks = TaskState(cards = cards))
        show(app)
        go(app.model::openBoard)
        go { app.model.openTask("a") }
        go { app.model.openTask("b") }

        back()
        assertEquals("a", (app.model.page.value as Page.TaskDetail).taskId)
        back()
        assertTrue(app.model.page.value is Page.Board)
        back()
        assertTrue(app.model.page.value is Page.Chat)
    }

    @Test
    fun aCoveredCommandSheetDoesNotEatTheBackKey() {
        val app = VelaAppFixture()
        show(app)
        compose.onNodeWithTag("composer-field").performTextInput("/")
        compose.waitForIdle()
        go(app.model::openStatus)
        back()
        assertTrue(app.model.page.value is Page.Chat)
        compose.onNodeWithTag("composer-field").assertIsDisplayed()
    }

    @Test
    fun theConversationsPageClosesToo() {
        show(VelaAppFixture())
        go { conversationsOpen.value = true }
        back()
        assertEquals(false, conversationsOpen.value)
    }
}
