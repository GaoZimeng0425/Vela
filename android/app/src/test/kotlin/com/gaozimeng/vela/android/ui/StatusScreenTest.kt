package com.gaozimeng.vela.android.ui

import androidx.activity.ComponentActivity
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import com.gaozimeng.vela.android.chat.PendingSend
import com.gaozimeng.vela.android.chat.SendState
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.net.VersionInfo
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** 「连接设备」页的几个动作,与没送到的那句底下的两个动作 */
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class StatusScreenTest {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    private val done = mutableListOf<String>()
    private val connected = LinkState.Connected("a:1", VersionInfo("0.9.0", "42", "vela.remote.v1", 1), 0, 0)

    private fun show(state: LinkState) {
        compose.setContent {
            StatusScreen(
                state = state,
                macName = "测试的 Mac",
                onScanAgain = { done += "扫码" },
                onRetry = { done += "重试" },
                onUnpair = { done += "解除" },
                onDisconnect = { done += "断开" },
                onConnect = { done += "连上" },
                hosts = listOf("a:1", "b:1"),
            )
        }
    }

    /** 解除配对在原处点两下;点了一下没接着点,过一会儿变回来 */
    @Test
    fun unpairingTakesTwoTaps() {
        show(connected)
        // 「解除配对」是卡的标题也是按钮的字:按钮是后一个
        val button = { compose.onAllNodesWithTextLast("解除配对…") }

        button().performScrollTo().performClick()
        compose.onNodeWithText("真的解除").assertIsDisplayed()
        assertEquals(emptyList<String>(), done)

        compose.mainClock.advanceTimeBy(3_500)
        compose.onNodeWithText("真的解除").assertDoesNotExist()

        button().performClick()
        compose.onNodeWithText("真的解除").performClick()
        assertEquals(listOf("解除"), done)
    }

    @Test
    fun aConnectedMacCanBeDisconnected() {
        show(connected)

        compose.onNodeWithText("断开").performClick()

        assertEquals(listOf("断开"), done)
    }

    @Test
    fun aDisconnectedMacCanBeConnected() {
        show(LinkState.Disconnected)

        compose.onNodeWithText("已断开").assertIsDisplayed()
        compose.onNodeWithText("断开").assertDoesNotExist()
        compose.onNodeWithText("连上").performClick()

        assertEquals(listOf("连上"), done)
    }

    /** 地址与版本默认收着,点开才有 */
    @Test
    fun diagnosticsAreClosedUntilTapped() {
        show(connected)
        compose.onNodeWithText("a:1").assertDoesNotExist()

        compose.onNodeWithText("诊断").performScrollTo().performClick()

        compose.onNodeWithText("a:1").performScrollTo().assertIsDisplayed()
    }

    @Test
    fun anUnsentLineCanBeResentOrDiscarded() {
        compose.setContent {
            PendingBubble(PendingSend("req-1", "你好", state = SendState.Unsure), { done += "重发 $it" }, { done += "删除 $it" })
        }

        compose.onNodeWithText("重发").performClick()
        compose.onNodeWithText("删除…").performClick()
        compose.mainClock.advanceTimeBy(SETTLE_MS * 2)
        compose.onNodeWithText(DISCARD_FOR_REAL).performClick()

        assertEquals(listOf("重发 req-1", "删除 req-1"), done)
    }

    private fun androidx.compose.ui.test.junit4.ComposeTestRule.onAllNodesWithTextLast(text: String) =
        onAllNodes(androidx.compose.ui.test.hasText(text)).let { nodes -> nodes[nodes.fetchSemanticsNodes().size - 1] }
}
