package com.gaozimeng.vela.android.ui.menu

import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.assert
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import com.gaozimeng.vela.android.Page
import com.gaozimeng.vela.android.VelaApp
import com.gaozimeng.vela.android.ui.nav.VelaAppFixture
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

/** 对话页右上角的菜单接在应用里:四行各去各的地方;顶栏别处照旧进连接页 */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class ChatMenuRoutesTest {
    @get:Rule
    val compose = createComposeRule()

    private val app = VelaAppFixture()

    @Before
    fun show() {
        compose.setContent {
            VelaTheme {
                VelaApp(
                    model = app.model,
                    chat = app.chat,
                    tasks = app.tasks,
                    commands = app.commands,
                    approvals = app.approvals,
                )
            }
        }
        compose.waitForIdle()
    }

    private fun pick(row: String) {
        compose.onNodeWithContentDescription("打开菜单").performClick()
        compose.waitForIdle()
        compose.onNodeWithText(row).performClick()
        compose.waitForIdle()
    }

    @Test
    fun theBoardRowOpensTheBoard() {
        pick("任务")
        assertTrue(app.model.page.value is Page.Board)
    }

    @Test
    fun theConversationsRowOpensTheConversations() {
        pick("会话")
        assertTrue(app.model.page.value is Page.Conversations)
        compose.onNodeWithText("会话").assertIsDisplayed()
    }

    @Test
    fun theDevicesRowOpensTheLinkPage() {
        pick("连接设备")
        assertTrue(app.model.page.value is Page.Status)
    }

    /** 没连着 Mac:这一下真的交了出去,没做成的那句回到对话页上 */
    @Test
    fun startingOverReachesTheMac() {
        compose.onNodeWithContentDescription("打开菜单").performClick()
        compose.waitForIdle()
        compose.mainClock.autoAdvance = false
        compose.onNodeWithText("重新开始对话…").performClick()
        compose.mainClock.advanceTimeBy(500)
        assertEquals(0, app.notices.size)
        compose.onNodeWithText("真的重新开始").performClick()
        compose.mainClock.advanceTimeBy(100)
        compose.waitForIdle()
        assertEquals(1, app.notices.size)
    }

    /** 「连接设备」那一行与顶栏说的是同一句 */
    @Test
    fun theDevicesRowSaysWhatTheTopBarSays() {
        compose.onNodeWithContentDescription("打开菜单").performClick()
        compose.waitForIdle()
        compose.onNodeWithText("正在连接…").assertExists()
        compose.onNodeWithText("测试的 Mac · 正在连接…").assertIsDisplayed()

        compose.runOnUiThread { app.model.disconnect() }
        compose.waitForIdle()
        compose.onNodeWithText("测试的 Mac · 已断开").assertIsDisplayed()
    }

    @Test
    fun theRestOfTheTopBarStillOpensTheLinkPage() {
        compose.onNodeWithText("测试的 Mac").assert(
            SemanticsMatcher("点了去「连接设备」") { it.config.getOrNull(SemanticsActions.OnClick)?.label == "连接设备" },
        )
        compose.onNodeWithText("测试的 Mac").performClick()
        compose.waitForIdle()
        assertTrue(app.model.page.value is Page.Status)
    }
}
