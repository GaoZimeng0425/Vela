package com.gaozimeng.vela.android.ui.nav

import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertTextEquals
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextInput
import com.gaozimeng.vela.android.Page
import com.gaozimeng.vela.android.VelaApp
import com.gaozimeng.vela.android.proto.TaskColumn
import com.gaozimeng.vela.android.tasks.TaskState
import com.gaozimeng.vela.android.ui.card
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** 点放行通知、重新配对、换一台 Mac、解除配对之后:盖在对话页上的全收走,一页也不留 */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class BackToChatTest {
    @get:Rule
    val compose = createComposeRule()

    private val app =
        VelaAppFixture(
            tasks = TaskState(cards = listOf(card("t1", TaskColumn.TASK_COLUMN_RUNNING, "进行中", "清理下载目录", "desktop"))),
        )

    @Before
    fun show() {
        compose.setContent {
            VelaTheme {
                VelaApp(model = app.model, chat = app.chat, tasks = app.tasks, commands = app.commands, approvals = app.approvals)
            }
        }
        compose.waitForIdle()
    }

    private fun go(step: () -> Unit) {
        compose.runOnUiThread(step)
        compose.waitForIdle()
    }

    private fun pairCode(
        token: String,
        name: String,
    ) = """{"host":"100.119.43.16","name":"$name","port":7791,"token":"$token","v":1}"""

    private fun openConversations() {
        compose.onNodeWithContentDescription("菜单").performClick()
        compose.waitForIdle()
        compose.onNodeWithText("会话").performClick()
        compose.waitForIdle()
        compose.onNodeWithTag("composer-field").assertDoesNotExist()
    }

    /** 只剩对话页:别的页的页头(都有「返回」)一个不剩 */
    private fun assertOnlyTheChat() {
        assertTrue("停在 ${app.model.page.value}", app.model.page.value is Page.Chat)
        compose.onNodeWithContentDescription("返回").assertDoesNotExist()
        compose.onNodeWithTag("composer-field").assertIsDisplayed()
    }

    @Test
    fun anApprovalNotificationClosesTheConversations() {
        openConversations()
        go { app.model.onApprovalTapped("r1") }
        assertOnlyTheChat()
    }

    @Test
    fun anApprovalNotificationClosesEveryOtherPage() {
        go(app.model::openStatus)
        go(app.model::openScanner)
        go { app.model.onApprovalTapped("r1") }
        assertOnlyTheChat()

        go(app.model::openBoard)
        go { app.model.openTask("t1") }
        go { app.model.onApprovalTapped("r2") }
        assertOnlyTheChat()
    }

    /** 从「连接设备」页扫码:同一台重新配对、换一台,都回到对话页;没发出去的草稿还在 */
    @Test
    fun scanningACodeLeavesOnlyTheChat() {
        compose.onNodeWithTag("composer-field").performTextInput("写到一半")
        listOf("fedcba9876543210" to "测试的 Mac", "00112233445566778899" to "另一台 Mac").forEach { (token, name) ->
            go(app.model::openStatus)
            go(app.model::openScanner)
            go { app.model.onPairCode(pairCode(token, name)) }
            assertEquals(token, app.store.current.value?.token)
            assertOnlyTheChat()
        }
        compose.onNodeWithTag("composer-field").assertTextEquals("写到一半")
    }

    @Test
    fun unpairingLeavesOnlyTheStartPage() {
        go(app.model::openStatus)
        go(app.model::unpair)
        assertEquals(Page.Start, app.model.page.value)
        compose.onNodeWithContentDescription("返回").assertDoesNotExist()
        compose.onNodeWithTag("composer-field").assertDoesNotExist()

        // 再配上:从干净的对话页开始,不翻出上一次停着的页
        go(app.model::openScanner)
        go { app.model.onPairCode(pairCode("0011223344556677", "测试的 Mac")) }
        assertOnlyTheChat()
    }

    /** 「断开」在「连接设备」页上点,「连上」在对话页的输入条上也点得到 */
    @Test
    fun disconnectingAndConnectingAreWired() {
        go(app.model::openStatus)
        compose.onNodeWithText("断开").performClick()
        compose.waitForIdle()
        assertEquals(true, app.store.current.value?.paused)

        go(app.model::closeStatus)
        compose.onNodeWithText("连上").performClick()
        compose.waitForIdle()
        assertEquals(false, app.store.current.value?.paused)
        assertOnlyTheChat()
    }
}
