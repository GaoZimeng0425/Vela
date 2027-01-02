package com.gaozimeng.vela.android.ui.nav

import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertTextEquals
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipe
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
            rows = 40,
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
        host: String = "100.119.43.15",
    ) = """{"host":"$host","name":"$name","port":7791,"token":"$token","v":1}"""

    /** 从「连接设备」页扫一个码 */
    private fun scan(code: String) {
        go(app.model::openStatus)
        go(app.model::openScanner)
        go { app.model.onPairCode(code) }
    }

    /** 写到一半,又往上翻了一段 */
    private fun leaveADraftAndScrollBack() {
        compose.onNodeWithTag("composer-field").performTextInput("写到一半")
        compose.waitForIdle()
        repeat(2) {
            compose.onRoot().performTouchInput { swipe(center, center.copy(y = center.y + 500f), durationMillis = 400) }
            compose.waitForIdle()
        }
        compose.onNodeWithTag("feed-latest").assertIsDisplayed()
    }

    private fun openConversations() {
        compose.onNodeWithContentDescription("打开菜单").performClick()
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

    /** 同一台 Mac 换了令牌、重新扫码:回到对话页,写到一半的草稿与翻到的位置都在 */
    @Test
    fun pairingTheSameMacAgainKeepsTheDraft() {
        leaveADraftAndScrollBack()
        scan(pairCode("fedcba9876543210", "测试的 Mac"))
        assertEquals("fedcba9876543210", app.store.current.value?.token)
        assertOnlyTheChat()
        compose.onNodeWithTag("composer-field").assertTextEquals("写到一半")
        compose.onNodeWithTag("feed-latest").assertIsDisplayed()
    }

    /** 换了另一台 Mac:上一台的草稿不带过去(会直接发给新的这台),位置也从底下重新开始 */
    @Test
    fun anotherMacStartsWithACleanChat() {
        leaveADraftAndScrollBack()
        scan(pairCode("00112233445566778899", "另一台 Mac", host = "100.119.43.16"))
        assertEquals("00112233445566778899", app.store.current.value?.token)
        assertOnlyTheChat()
        compose.onNodeWithText("写到一半").assertDoesNotExist()
        compose.onNodeWithTag("feed-latest").assertDoesNotExist()
        compose.onNodeWithText("第 40 句话").assertIsDisplayed()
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
