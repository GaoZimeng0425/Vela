package com.gaozimeng.vela.android.ui

import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipe
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.chat.ChatModel
import com.gaozimeng.vela.android.chat.ConversationState
import com.gaozimeng.vela.android.chat.FeedItem
import com.gaozimeng.vela.android.net.LinkState
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** 消息列表怎么动:停在底时跟着新的走,翻上去了就不动;展开一轮时点的那一行留在手指底下 */
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class ChatFeedMotionTest {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    @After
    fun tearDown() {
        scope.cancel()
    }

    private fun setPage(state: ConversationState): ChatModel {
        val chat = chatWith(scope, state)
        compose.setContent { ChatScreen(chat = chat, linkState = LinkState.Unpaired, macName = "测试的 Mac", onOpenStatus = {}) }
        compose.waitForIdle()
        return chat
    }

    @Test
    fun aReplyTakesTheWholeWidth() {
        val text = "回复占满内容的宽,右边不空出一条。".repeat(4)
        setPage(ConversationState(rows = listOf(replyRow(1, text))))

        val bounds = compose.onNodeWithText(text, substring = true).getUnclippedBoundsInRoot()

        // 屏宽 360,列表左边 24(让开指示条)、右边 16,气泡里左右各 12
        assertEquals(296f, (bounds.right - bounds.left).value, 1f)
    }

    @Test
    fun somethingNewIsShownWhenTheListIsAtTheBottom() {
        val chat = setPage(ConversationState(rows = longReplies(12)))

        compose.runOnIdle { chat.announce("已压缩这场对话") }
        compose.waitForIdle()

        val notice = compose.onNodeWithText("已压缩这场对话")
        notice.assertIsDisplayed()
        val composer = compose.onNodeWithText("说点什么…", useUnmergedTree = true).getUnclippedBoundsInRoot()
        assertTrue("新来的那行压在输入条底下", notice.getUnclippedBoundsInRoot().bottom < composer.top)
    }

    @Test
    fun theHeaderYouTapStaysWhereItIsWhenTheTurnOpens() {
        setPage(
            ConversationState(
                rows =
                longReplies(3) + saidRow(10, "看看今天的安排", header = doneHeader("已工作 12 秒")) +
                    (11L..14L).map { stepRow(it, "翻记录 $it", turnId = 10) } + replyRow(20, "今天有三件安排。", turnId = 10),
            ),
        )
        val header = compose.onNodeWithText("已工作 12 秒")
        val before = header.getUnclippedBoundsInRoot().top

        header.performClick()
        compose.waitForIdle()

        compose.onNodeWithText("翻记录 11").assertIsDisplayed()
        assertEquals(before.value, header.getUnclippedBoundsInRoot().top.value, 1f)
        assertTrue(compose.onNodeWithText("翻记录 11").getUnclippedBoundsInRoot().top > before + 20.dp)
    }

    /** 手指往下拖一截,往更早的翻 */
    private fun scrollBack(px: Float = 300f) {
        compose.onRoot().performTouchInput { swipe(center, center.copy(y = center.y + px), durationMillis = 400) }
        compose.waitForIdle()
    }

    private fun composerTop() = compose.onNodeWithTag("composer-surface").getUnclippedBoundsInRoot().top

    @Test
    fun theWayBackShowsOnlyAfterScrollingAwayAndTakesYouThere() {
        setPage(ConversationState(rows = longReplies(12)))
        compose.onNodeWithTag("feed-latest").assertDoesNotExist()

        scrollBack()
        val pill = compose.onNodeWithTag("feed-latest")
        pill.assertIsDisplayed()
        assertTrue("「回到最新」压在输入条上", pill.getUnclippedBoundsInRoot().bottom <= composerTop())
        pill.performClick()
        compose.waitForIdle()

        compose.onNodeWithTag("feed-latest").assertDoesNotExist()
        val last = compose.onNodeWithText("第 12 段", substring = true).getUnclippedBoundsInRoot()
        assertTrue("最后一条没有全露出来", last.bottom < composerTop())
    }

    @Test
    fun aSmallNudgeDoesNotCountAsScrollingAway() {
        setPage(ConversationState(rows = longReplies(12)))

        // 40dp,比 56dp 近(拖动起步那一小段不算在内)
        scrollBack(80f)

        compose.onNodeWithTag("feed-latest").assertDoesNotExist()
    }

    @Test
    fun sendingTakesYouBackToTheLatest() {
        setPage(ConversationState(rows = longReplies(12)))
        repeat(3) { scrollBack(500f) }
        compose.onNodeWithTag("feed-latest").assertIsDisplayed()

        compose.onNodeWithTag("composer-field").performTextInput("把周报写了吧")
        compose.onNodeWithTag("composer-send").performClick()
        compose.waitForIdle()

        // 这台没连 Mac:那句话留在最末,底下写着「连上就发」。看得见它就是回到底了
        compose.onNodeWithText("把周报写了吧").assertIsDisplayed()
        compose.onNodeWithText("连上就发").assertIsDisplayed()
        compose.onNodeWithTag("feed-latest").assertDoesNotExist()
    }

    @Test
    fun theLastMessageMovesWithTheComposerInTheSameFrameAsTheKeyboard() {
        setPage(ConversationState(rows = longReplies(12)))
        val last = compose.onNodeWithText("第 12 段", substring = true)
        val top = composerTop()
        val gap = top - last.getUnclippedBoundsInRoot().bottom

        compose.mainClock.autoAdvance = false
        compose.runOnUiThread { compose.activity.dispatchKeyboard(visible = true) }
        repeat(2) {
            compose.mainClock.advanceTimeByFrame()
            val now = composerTop()
            assertEquals("最后一条没跟上输入条", gap.value, (now - last.getUnclippedBoundsInRoot().bottom).value, 1f)
        }
        assertTrue("输入条没有跟着键盘升起来", composerTop() < top - 100.dp)
    }

    @Test
    fun whatYouAreReadingStaysPutWhileTheReplyIsStillBeingWritten() {
        val rows = longReplies(12).map { FeedItem.RowItem(it) }
        var feed by mutableStateOf<List<FeedItem>>(rows + FeedItem.Draft("正在写的一段。".repeat(30)))
        compose.setContent {
            FeedList(
                scroll = rememberFeedScroll(),
                feed = feed,
                more = false,
                topClear = 0.dp,
                bottomClear = 0.dp,
                onLoadOlder = {},
                onToggle = {},
                onDismissNotice = {},
                onResend = {},
                onDiscard = {},
                modifier = Modifier.fillMaxSize(),
            )
        }
        scrollBack()
        val reading = compose.onNodeWithText("第 12 段", substring = true)
        val before = reading.getUnclippedBoundsInRoot().top

        compose.runOnIdle { feed = rows + FeedItem.Draft("正在写的一段。".repeat(60)) }
        compose.waitForIdle()

        assertEquals(before.value, reading.getUnclippedBoundsInRoot().top.value, 1f)
    }

    @Test
    fun aFlickAwayIsNotPulledBackByAMessageThatArrivesMidFlight() {
        val rows = longReplies(12).map { FeedItem.RowItem(it) }
        var feed by mutableStateOf<List<FeedItem>>(rows)
        lateinit var scroll: FeedScroll
        compose.setContent {
            scroll = rememberFeedScroll()
            FeedList(
                scroll = scroll,
                feed = feed,
                more = false,
                topClear = 0.dp,
                bottomClear = 0.dp,
                onLoadOlder = {},
                onToggle = {},
                onDismissNotice = {},
                onResend = {},
                onDiscard = {},
                modifier = Modifier.fillMaxSize(),
            )
        }
        compose.waitForIdle()

        // 手指只走了 40dp 就松开,惯性把它带出 56dp 之外
        compose.mainClock.autoAdvance = false
        compose.onRoot().performTouchInput { swipe(center, center.copy(y = center.y + 80f), durationMillis = 40) }
        assertTrue("松手时应当还在离底 56dp 以内", scroll.nearLatest)
        var frames = 0
        while (scroll.nearLatest && frames < MAX_FLING_FRAMES) {
            compose.mainClock.advanceTimeByFrame()
            frames += 1
        }
        assertTrue("惯性没有把列表带出去", !scroll.nearLatest && scroll.list.isScrollInProgress)

        // 半空中来了一条新的:照旧往上走,不拽回底
        compose.runOnUiThread { feed = rows + FeedItem.RowItem(replyRow(99, "新来的一条")) }
        compose.mainClock.advanceTimeBy(3_000)

        assertTrue("被拽回了底", !scroll.nearLatest && !scroll.following)
        assertTrue(scroll.list.firstVisibleItemIndex >= 1)
    }

    private companion object {
        const val MAX_FLING_FRAMES = 60
    }
}
