package com.gaozimeng.vela.android.ui.menu

import androidx.compose.runtime.mutableStateOf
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
    private val conversationsOpen = mutableStateOf(false)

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
                    conversationsOpen = conversationsOpen,
                )
            }
        }
        compose.waitForIdle()
    }

    private fun pick(row: String) {
        compose.onNodeWithContentDescription("菜单").performClick()
        compose.waitForIdle()
        compose.onNodeWithText(row).performClick()
        compose.waitForIdle()
    }

    @Test
    fun theBoardRowOpensTheBoard() {
        pick("任务看板")
        assertTrue(app.model.page.value is Page.Board)
    }

    @Test
    fun theConversationsRowOpensTheConversations() {
        pick("会话")
        assertTrue(conversationsOpen.value)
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
        compose.onNodeWithContentDescription("菜单").performClick()
        compose.waitForIdle()
        compose.mainClock.autoAdvance = false
        compose.onNodeWithText("重新开始对话").performClick()
        compose.mainClock.advanceTimeBy(500)
        assertEquals(0, app.notices.size)
        compose.onNodeWithText("真的重新开始").performClick()
        compose.mainClock.advanceTimeBy(100)
        compose.waitForIdle()
        assertEquals(1, app.notices.size)
    }

    @Test
    fun theRestOfTheTopBarStillOpensTheLinkPage() {
        compose.onNodeWithText("测试的 Mac").performClick()
        compose.waitForIdle()
        assertTrue(app.model.page.value is Page.Status)
    }
}
