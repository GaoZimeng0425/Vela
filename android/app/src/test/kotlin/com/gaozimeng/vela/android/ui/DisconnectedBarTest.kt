package com.gaozimeng.vela.android.ui

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertTextEquals
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextInput
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.ui.nav.VelaAppFixture
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** 用户点了「断开」:输入条换成「已断开」与「连上」,草稿留着;只是连不上的时候照旧能打字 */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class DisconnectedBarTest {
    @get:Rule
    val compose = createComposeRule()

    private val app = VelaAppFixture(rows = 2)
    private var linkState by mutableStateOf<LinkState>(LinkState.Connecting("a:1", 1, 1))
    private var connects = 0

    private fun show() {
        compose.setContent {
            VelaTheme {
                ChatScreen(
                    chat = app.chat,
                    linkState = linkState,
                    macName = "测试的 Mac",
                    onOpenStatus = {},
                    onConnect = { connects += 1 },
                )
            }
        }
        compose.waitForIdle()
    }

    private fun become(state: LinkState) {
        compose.runOnUiThread { linkState = state }
        compose.waitForIdle()
    }

    @Test
    fun theDraftWaitsBehindTheBarAndComesBack() {
        show()
        compose.onNodeWithTag(FIELD).performTextInput("明天提醒我带电脑")
        become(LinkState.Disconnected)

        compose.onNodeWithTag(FIELD).assertDoesNotExist()
        compose.onNodeWithTag(BAR).assertIsDisplayed()
        compose.onNodeWithText("第 2 句话").assertIsDisplayed()
        compose.onNodeWithText("连上").performClick()
        assertEquals(1, connects)

        become(LinkState.Connecting("a:1", 1, 1))
        compose.onNodeWithTag(BAR).assertDoesNotExist()
        compose.onNodeWithTag(FIELD).assertTextEquals("明天提醒我带电脑")
    }

    /** 连上的那一下是变过去的:中途两样都在 */
    @Test
    fun comingBackIsATransition() {
        linkState = LinkState.Disconnected
        show()
        compose.mainClock.autoAdvance = false
        become(LinkState.Connecting("a:1", 1, 1))
        repeat(3) { compose.mainClock.advanceTimeByFrame() }
        compose.onNodeWithTag(BAR).assertExists()
        compose.onNodeWithTag(FIELD).assertExists()
        compose.mainClock.advanceTimeBy(1_000)
        compose.onNodeWithTag(BAR).assertDoesNotExist()
    }

    /** 换挡的小卡开着时断开:小卡跟着输入条一起收,不留一层压暗的底 */
    @Test
    fun anOpenPickerGoesAwayWithTheComposer() {
        show()
        compose.onNodeWithTag("composer-chip").performClick()
        compose.waitForIdle()
        compose.onNodeWithTag("picker-scrim").assertExists()
        become(LinkState.Disconnected)
        compose.onNodeWithTag("picker-scrim").assertDoesNotExist()
        become(LinkState.Connecting("a:1", 1, 1))
        compose.onNodeWithTag("picker-scrim").assertDoesNotExist()
    }

    /** 连不上不是断开:照旧能打字,发出的话排着队 */
    @Test
    fun anUnreachableMacStillTakesWords() {
        show()
        become(LinkState.Unreachable(tried = 2))
        compose.onNodeWithTag(BAR).assertDoesNotExist()
        compose.onNodeWithTag(FIELD).performTextInput("连上就发这句")
        compose.waitForIdle()
        compose.onNodeWithTag("composer-send").performClick()
        compose.waitForIdle()
        assertEquals(listOf("连上就发这句"), app.chat.pending.value.map { it.text })
        compose.onNodeWithText("连上就发这句").assertIsDisplayed()
    }

    private companion object {
        const val FIELD = "composer-field"
        const val BAR = "disconnected-bar"
    }
}
