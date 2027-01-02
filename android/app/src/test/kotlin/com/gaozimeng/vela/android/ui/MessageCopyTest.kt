package com.gaozimeng.vela.android.ui

import android.content.ClipboardManager
import androidx.activity.ComponentActivity
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.performClick
import com.gaozimeng.vela.android.chat.ConversationState
import com.gaozimeng.vela.android.chat.FeedItem
import com.gaozimeng.vela.android.chat.PendingSend
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.net.VersionInfo
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** 消息下面的「复制」:点按钮拿到整条文字;草稿不给复制;还没送到的没有;接进对话页后进剪贴板、图标换成「已复制」的对勾 */
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [30], qualifiers = "w432dp-h936dp-port-xhdpi")
class MessageCopyTest {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    @After
    fun tearDown() {
        scope.cancel()
    }

    /** 点「复制」:整条回复的文字交给上面 */
    @Test
    fun tappingCopyHandsOverTheWholeMessage() {
        var copied: String? = null
        compose.setContent {
            VelaTheme {
                FeedItemView(
                    item = FeedItem.RowItem(replyRow(1, "整条回复的文字").toBuilder().setTimeMs(1_000).build()),
                    onToggle = {},
                    onResumeFollow = {},
                    onDismissNotice = {},
                    onCopy = { copied = it },
                )
            }
        }
        compose.onNodeWithTag("feed-copy").performClick()
        assertEquals("整条回复的文字", copied)
    }

    /** 还在写的草稿不给复制:按钮摆着(高度跟写完的行一样)但没有点击动作 */
    @Test
    fun aDraftsCopyButtonHasNoClickAction() {
        var copied: String? = null
        compose.setContent {
            VelaTheme {
                FeedItemView(
                    item = FeedItem.Draft("还在写", timed = true),
                    onToggle = {},
                    onResumeFollow = {},
                    onDismissNotice = {},
                    onCopy = { copied = it },
                )
            }
        }
        compose.onNodeWithTag("feed-copy").assertExists()
        // 禁用的按钮点了也没反应:没有字交给上面
        compose.onNodeWithTag("feed-copy").performClick()
        assertEquals(null, copied)
    }

    /** 接进对话页:点「复制」进剪贴板,原处图标换成对勾 */
    @Test
    fun copyingPutsTheTextOnTheClipboardAndTicks() {
        val chat = chatWith(scope, ConversationState(rows = listOf(replyRow(1, "这一句回答"))))
        compose.setContent {
            VelaTheme {
                ChatScreen(
                    chat = chat,
                    linkState = LinkState.Connected("100.119.43.15:7791", VersionInfo("0.9.0", "42", "vela.remote.v1", 1), 0, 0),
                    macName = "测试的 Mac",
                    onOpenStatus = {},
                    now = 60_000,
                )
            }
        }
        compose.onNodeWithTag("feed-copy").performClick()
        compose.waitForIdle()
        val clipboard = compose.activity.getSystemService(ClipboardManager::class.java)
        assertEquals("这一句回答", clipboard.primaryClip?.getItemAt(0)?.text?.toString())
        compose.onNodeWithContentDescription("已复制").assertExists()
    }

    /** 还没送到的那句:上面没人接复制,不出「复制」——出了就是点了没反应的哑按钮 */
    @Test
    fun aPendingMessageHasNoCopyButton() {
        compose.setContent {
            VelaTheme {
                FeedItemView(
                    item = FeedItem.Pending(PendingSend("req-1", "还没送到的话")),
                    onToggle = {},
                    onResumeFollow = {},
                    onDismissNotice = {},
                )
            }
        }
        compose.onNodeWithTag("feed-copy").assertDoesNotExist()
    }
}
