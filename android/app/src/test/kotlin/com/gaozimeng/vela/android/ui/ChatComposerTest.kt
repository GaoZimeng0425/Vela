package com.gaozimeng.vela.android.ui

import android.Manifest
import android.app.Application
import android.view.ViewGroup
import androidx.activity.ComponentActivity
import androidx.compose.ui.test.assertHeightIsEqualTo
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.assertIsNotFocused
import androidx.compose.ui.test.assertTextContains
import androidx.compose.ui.test.click
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTouchInput
import androidx.core.graphics.Insets
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.test.core.app.ApplicationProvider
import com.gaozimeng.vela.android.chat.ChatModel
import com.gaozimeng.vela.android.chat.ConversationState
import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.net.ConversationStream
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.net.RemoteLink
import com.gaozimeng.vela.android.net.RemoteSession
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/**
 * 输入条接进真的对话页([ChatScreen])之后怎么进、怎么退编辑:点消息列表、收键盘、按返回键。
 * 键盘用系统下发的 insets 装出来;手机上键盘开着时的第一下返回被系统拿去收键盘,应用只看得见 insets 变了。
 */
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class ChatComposerTest {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private lateinit var chat: ChatModel

    @Before
    fun setUp() {
        shadowOf(ApplicationProvider.getApplicationContext<Application>()).grantPermissions(Manifest.permission.RECORD_AUDIO)
        chat = ChatModel(scope, ConversationStream(scope, IdleLink(), initialState = ConversationState()))
        compose.setContent {
            ChatScreen(chat = chat, linkState = LinkState.Unpaired, macName = "测试的 Mac", onOpenStatus = {})
        }
    }

    @After
    fun tearDown() {
        scope.cancel()
    }

    private fun keyboard(visible: Boolean) {
        compose.runOnUiThread { compose.activity.dispatchKeyboard(visible) }
        compose.waitForIdle()
    }

    private fun back() {
        compose.waitForIdle()
        compose.runOnUiThread { compose.activity.onBackPressedDispatcher.onBackPressed() }
        compose.waitForIdle()
    }

    /** 点进输入框、键盘起来,打上 [text] */
    private fun type(text: String) {
        compose.onNodeWithTag("composer-field").performClick()
        keyboard(visible = true)
        compose.onNodeWithTag("composer-field").performTextInput(text)
    }

    private fun sentTexts(): List<String> = chat.pending.value.map { it.text }

    @Test
    fun tappingTheMessageListEndsEditing() {
        type("草稿")

        compose.onRoot().performTouchInput { click(center.copy(y = height * 0.3f)) }

        compose.onNodeWithTag("composer-field").assertIsNotFocused()
        compose.onNodeWithTag("composer-field").assertTextContains("草稿")
    }

    /** 收起只有一行:草稿从开头显示、末尾省略号;回到编辑就照旧 */
    @Test
    fun aCollapsedDraftShowsItsBeginning() {
        type("帮我把这周的周报写了吧,顺带看看报价单")
        compose.onNodeWithTag("composer-draft-line", useUnmergedTree = true).assertDoesNotExist()

        compose.onRoot().performTouchInput { click(center.copy(y = height * 0.3f)) }
        compose.onNodeWithTag("composer-draft-line", useUnmergedTree = true).assertIsDisplayed()

        compose.onNodeWithTag("composer-field").performClick()
        compose.onNodeWithTag("composer-field").assertIsFocused()
        compose.onNodeWithTag("composer-draft-line", useUnmergedTree = true).assertDoesNotExist()
    }

    @Test
    fun hidingTheKeyboardEndsEditing() {
        type("草稿")

        keyboard(visible = false)

        compose.onNodeWithTag("composer-field").assertIsNotFocused()
        compose.onNodeWithTag("composer-surface").assertHeightIsEqualTo(ComposerCollapsedHeight)
    }

    /** 收过一次键盘之后马上再点:键盘还没起来,不能当成又收了一次 */
    @Test
    @Config(sdk = [30])
    fun tappingAgainRightAfterTheKeyboardHidKeepsTheFocus() {
        type("草稿")
        keyboard(visible = false)

        compose.onNodeWithTag("composer-field").performClick()

        compose.onNodeWithTag("composer-field").assertIsFocused()
    }

    @Test
    fun hidingTheKeyboardLeavesTheOpenSheetAndBackWalksOutOfIt() {
        type("/resume")
        compose.onNodeWithTag("composer-send").performClick()
        compose.onNodeWithText("旧对话").assertIsDisplayed()

        // 键盘收了,弹窗还在:剩下的高度都给它
        keyboard(visible = false)
        compose.onNodeWithText("旧对话").assertIsDisplayed()

        // 再按:先退回命令列表,再收弹窗;键盘早收了,弹窗一收也就不在编辑了
        back()
        compose.onNodeWithTag("composer-sheet").assertIsDisplayed()
        compose.onNodeWithText("旧对话").assertDoesNotExist()
        back()
        compose.onNodeWithTag("composer-sheet").assertDoesNotExist()
        compose.onNodeWithTag("composer-field").assertIsNotFocused()
        assertEquals(emptyList<String>(), sentTexts())
    }

    @Test
    fun backWithoutAKeyboardOnScreenEndsEditing() {
        // 接着实体键盘:软键盘一直没起来,返回键直接到应用
        compose.onNodeWithTag("composer-field").performClick()
        compose.onNodeWithTag("composer-field").assertIsFocused()

        back()

        compose.onNodeWithTag("composer-field").assertIsNotFocused()
    }

    @Test
    fun aCommandLeftInThePillStillRunsInsteadOfBeingSent() {
        type("/resume")
        compose.onRoot().performTouchInput { click(center.copy(y = height * 0.1f)) }
        compose.onNodeWithTag("composer-field").assertIsNotFocused()

        compose.onNodeWithTag("composer-send").performClick()

        assertEquals(emptyList<String>(), sentTexts())
        compose.onNodeWithText("旧对话").assertIsDisplayed()
    }

    @Test
    fun comingBackToAResumeDraftStartsFromTheCommandList() {
        type("/resume")
        compose.onNodeWithTag("composer-send").performClick()
        compose.onRoot().performTouchInput { click(center.copy(y = height * 0.1f)) }
        compose.onNodeWithTag("composer-sheet").assertDoesNotExist()

        compose.onNodeWithTag("composer-field").performClick()

        compose.onNodeWithTag("composer-sheet").assertIsDisplayed()
        compose.onNodeWithText("旧对话").assertDoesNotExist()
    }

    @Test
    fun thePageBehindTheCardIsHiddenFromTheScreenReader() {
        compose.onNodeWithTag("composer-chip").performClick()

        compose.onNodeWithTag("picker").assertIsDisplayed()
        compose.onNodeWithText("还没有消息", substring = true).assertDoesNotExist()
        compose.onNodeWithText("测试的 Mac").assertDoesNotExist()
        // 小卡是从输入条上长出来的,输入条还在
        compose.onNodeWithTag("composer-field").assertIsDisplayed()
    }

    @Test
    fun theCardSaysWhyItIsEmptyBeforeTheMacIsReached() {
        compose.onNodeWithTag("composer-chip").performClick()

        compose.onNodeWithTag("picker-empty").assertIsDisplayed()
        compose.onNodeWithText("思考强度").assertDoesNotExist()
    }

    @Test
    fun tappingAnywhereOutsideClosesTheCard() {
        compose.onNodeWithTag("composer-chip").performClick()

        compose.onRoot().performTouchInput { click(center.copy(y = height * 0.3f)) }

        compose.onNodeWithTag("picker").assertDoesNotExist()
        compose.onNodeWithTag("picker-scrim").assertDoesNotExist()
    }

    @Test
    fun backClosesTheCardFirstAndEditingGoesOn() {
        compose.onNodeWithTag("composer-field").performClick()
        compose.onNodeWithTag("composer-chip").performClick()

        back()

        compose.onNodeWithTag("picker").assertDoesNotExist()
        compose.onNodeWithTag("composer-field").assertIsFocused()
    }

    @Test
    fun hidingTheKeyboardClosesTheCardToo() {
        type("草稿")
        compose.onNodeWithTag("composer-chip").performClick()

        keyboard(visible = false)

        compose.onNodeWithTag("picker").assertDoesNotExist()
        compose.onNodeWithTag("composer-field").assertIsNotFocused()
    }
}

/** 一条不连 Mac 的连接:页面照画,什么都不下发 */
private class IdleLink : RemoteLink {
    override val state = MutableStateFlow<LinkState>(LinkState.Unpaired)
    override val session = MutableStateFlow<RemoteSession?>(null)

    override fun start(pairing: Pairing) {}

    override fun stop() {}
}

/** 系统下发「键盘起来了 / 收了」的 insets。手机上收键盘的那一下返回被系统拿去,应用只看得见这个 */
internal fun ComponentActivity.dispatchKeyboard(visible: Boolean) {
    val insets =
        WindowInsetsCompat
            .Builder()
            .setInsets(WindowInsetsCompat.Type.ime(), Insets.of(0, 0, 0, if (visible) KEYBOARD_PX else 0))
            .setVisible(WindowInsetsCompat.Type.ime(), visible)
            .build()
    ViewCompat.dispatchApplyWindowInsets(findViewById<ViewGroup>(android.R.id.content).getChildAt(0), insets)
}

private const val KEYBOARD_PX = 600
