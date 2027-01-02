package com.gaozimeng.vela.android.ui

import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.SemanticsMatcher
import androidx.compose.ui.test.SemanticsNodeInteraction
import androidx.compose.ui.test.assert
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsNotSelected
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.hasAnyDescendant
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithContentDescription
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.test.swipe
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.chat.ChatModel
import com.gaozimeng.vela.android.chat.ConversationState
import com.gaozimeng.vela.android.chat.FeedItem
import com.gaozimeng.vela.android.chat.applyHistory
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.proto.HistoryReply
import com.gaozimeng.vela.android.proto.Row
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** 对话页左边的用户消息指示条:一句话一条,点一下跳过去,按住上下滑先看开头 */
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class MessageRailTest {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    @After
    fun tearDown() {
        scope.cancel()
    }

    /** [count] 轮:一句问话加一段铺得开的回复 */
    private fun turns(count: Int): List<Row> =
        (1L..count).flatMap {
            listOf(saidRow(it * 10, "第 $it 问"), replyRow(it * 10 + 1, "第 $it 答:" + "回复写得长一些才翻得动。".repeat(12), turnId = it * 10))
        }

    private fun setPage(state: ConversationState): ChatModel {
        val chat = chatWith(scope, state)
        compose.setContent { ChatScreen(chat = chat, linkState = LinkState.Unpaired, macName = "测试的 Mac", onOpenStatus = {}) }
        compose.waitForIdle()
        return chat
    }

    /** 只有列表与指示条(翻页不经连接,直接换行) */
    @Composable
    private fun RailOverList(rows: List<Row>) {
        val scroll = rememberFeedScroll()
        val jumps = rememberCoroutineScope()
        val feed = rows.map { FeedItem.RowItem(it) }
        Box(Modifier.fillMaxSize()) {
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
            MessageRail(scroll = scroll, feed = feed, onJump = { jumps.launch { scroll.jumpTo(it) } }, modifier = Modifier.fillMaxSize())
        }
    }

    private fun hasTextOf(text: String): SemanticsMatcher = hasText(text) or hasAnyDescendant(hasText(text))

    private fun mark(n: Int): SemanticsNodeInteraction = compose.onNodeWithContentDescription("跳到:第 $n 问")

    private fun marks() = compose.onAllNodesWithContentDescription("跳到:", substring = true).fetchSemanticsNodes().size

    private fun rail() = compose.onNodeWithTag("message-rail")

    private fun said(n: Int) = compose.onNodeWithText("第 $n 问")

    /** 顶栏里那行名字的底:可视区从它往下还有一截渐变 */
    private fun topBarBottom() = compose.onNodeWithText("测试的 Mac", useUnmergedTree = true).getUnclippedBoundsInRoot().bottom

    private fun composerTop() = compose.onNodeWithTag("composer-surface").getUnclippedBoundsInRoot().top

    /** 点第 [n] 条(从 1 数)画着的那个位置 */
    private fun tapMark(n: Int) {
        val y = mark(n).getUnclippedBoundsInRoot().let { (it.top + it.bottom) / 2 - rail().getUnclippedBoundsInRoot().top }
        rail().performTouchInput {
            down(centerLeft.copy(y = y.toPx()))
            up()
        }
        compose.waitForIdle()
    }

    @Test
    fun oneBarForEachThingYouSaidAndNoneForJustOne() {
        setPage(ConversationState(rows = turns(1)))

        assertEquals(0, marks())
        rail().assertDoesNotExist()
    }

    @Test
    fun theBarsSitInTheLeftMarginCentredInTheConversation() {
        setPage(ConversationState(rows = turns(4)))

        assertEquals(4, marks())
        val band = rail().getUnclippedBoundsInRoot()
        assertEquals(0f, band.left.value, 0.5f)
        assertEquals(36f, band.right.value, 0.5f)
        assertEquals(48f, (band.bottom - band.top).value, 0.5f)
        val middle = (topBarBottom() + composerTop()) / 2
        // 输入条自己的玻璃面外面还有一段渐变,居中按可视区算,差不出这一段
        assertEquals(middle.value, ((band.top + band.bottom) / 2).value, 24f)
    }

    @Test
    fun theOneYouAreReadingIsMarkedAndFollowsTheScroll() {
        setPage(ConversationState(rows = turns(6)))
        mark(1).assertIsNotSelected()

        tapMark(3)

        mark(3).assertIsSelected()
        mark(6).assertIsNotSelected()
        repeat(3) { compose.onRoot().performTouchInput { swipe(center, center.copy(y = center.y + 500f), durationMillis = 400) } }
        compose.waitForIdle()
        mark(3).assertIsNotSelected()
    }

    @Test
    fun atTheBottomTheLastOneIsMarked() {
        setPage(ConversationState(rows = turns(6)))

        mark(6).assertIsSelected()
    }

    @Test
    fun scrolledUpTheMarkIsTheTurnAtTheTop() {
        setPage(ConversationState(rows = turns(6)))

        compose.onRoot().performTouchInput { swipe(center, center.copy(y = center.y + 300f), durationMillis = 400) }
        compose.waitForIdle()

        mark(6).assertIsNotSelected()
        compose.onNodeWithTag("feed-latest").assertIsDisplayed()
    }

    @Test
    fun aConversationThatFitsOnOneScreenMarksTheLastOne() {
        setPage(ConversationState(rows = (1L..3L).flatMap { listOf(saidRow(it * 10, "第 $it 问"), replyRow(it * 10 + 1, "好。", turnId = it * 10)) }))

        mark(3).assertIsSelected()
        mark(1).assertIsNotSelected()
    }

    @Test
    fun tappingABarPutsThatSentenceAtTheTopAndStopsFollowing() {
        val chat = setPage(ConversationState(rows = turns(8)))

        tapMark(2)

        said(2).assertIsDisplayed()
        val top = said(2).getUnclippedBoundsInRoot().top
        // 顶栏底下:让过那一轮上面的空当与气泡内边
        assertTrue("没停在顶上:$top", top >= topBarBottom() && top <= topBarBottom() + 90.dp)
        compose.onNodeWithTag("feed-latest").assertIsDisplayed()

        compose.runOnIdle { chat.announce("新来的一行") }
        compose.waitForIdle()
        assertEquals(top.value, said(2).getUnclippedBoundsInRoot().top.value, 1f)
    }

    @Test
    fun jumpingToTheLastTurnKeepsFollowing() {
        val chat = setPage(ConversationState(rows = turns(5) + saidRow(90, "第 6 问") + replyRow(91, "好。", turnId = 90)))

        tapMark(6)

        mark(6).assertIsSelected()
        compose.onNodeWithTag("feed-latest").assertDoesNotExist()
        compose.runOnIdle { chat.announce("新来的一行") }
        compose.waitForIdle()
        compose.onNodeWithText("新来的一行").assertIsDisplayed()
    }

    @Test
    fun holdingAndSlidingShowsTheSentenceAndJumpsOnRelease() {
        setPage(ConversationState(rows = turns(6)))
        val before = said(6).getUnclippedBoundsInRoot().top

        rail().performTouchInput {
            down(topCenter.copy(y = 1.dp.toPx()))
            moveTo(topCenter.copy(y = 22.dp.toPx()))
        }
        compose.waitForIdle()
        compose.onNodeWithTag("rail-peek").assertIsDisplayed()
        compose.onNodeWithTag("rail-peek").assert(hasTextOf("第 2 问"))
        mark(2).assertIsSelected()
        // 手指还按着:列表不动
        assertEquals(before.value, said(6).getUnclippedBoundsInRoot().top.value, 1f)

        rail().performTouchInput { moveTo(topCenter.copy(y = 30.dp.toPx())) }
        rail().performTouchInput { up() }
        compose.waitForIdle()

        compose.onNodeWithTag("rail-peek").assertDoesNotExist()
        said(3).assertIsDisplayed()
        assertTrue(said(3).getUnclippedBoundsInRoot().top <= topBarBottom() + 90.dp)
    }

    /** 话少时整列很矮:手指落在它下面一点、往上滑,也算在指示条上滑 */
    @Test
    fun aSlideMayStartJustOutsideTheBars() {
        setPage(ConversationState(rows = turns(4)))

        rail().performTouchInput {
            down(bottomCenter.copy(y = bottom + 16.dp.toPx()))
            moveTo(bottomCenter.copy(y = 18.dp.toPx()))
            up()
        }
        compose.waitForIdle()

        mark(2).assertIsSelected()
        said(2).assertIsDisplayed()
    }

    /** 滑到一半手指被系统收走(锤子的长按菜单):跳到滑到的那一条 */
    @Test
    fun aSlideTakenAwayBySystemStillJumps() {
        setPage(ConversationState(rows = turns(6)))

        rail().performTouchInput {
            down(topCenter.copy(y = 1.dp.toPx()))
            moveTo(topCenter.copy(y = 22.dp.toPx()))
            cancel()
        }
        compose.waitForIdle()

        mark(2).assertIsSelected()
    }

    /** 一甩就松手:中间一帧都没画,照样得跳 */
    @Test
    fun aQuickSlideStillJumps() {
        setPage(ConversationState(rows = turns(6)))

        rail().performTouchInput {
            down(topCenter.copy(y = 1.dp.toPx()))
            moveTo(topCenter.copy(y = 22.dp.toPx()))
            up()
        }
        compose.waitForIdle()

        mark(2).assertIsSelected()
    }

    @Test
    fun holdingStillShowsTheSentenceToo() {
        setPage(ConversationState(rows = turns(6)))

        rail().performTouchInput { down(topCenter.copy(y = 4.dp.toPx())) }
        compose.mainClock.advanceTimeBy(600)
        compose.waitForIdle()

        compose.onNodeWithTag("rail-peek").assert(hasTextOf("第 1 问"))
        rail().performTouchInput { cancel() }
        compose.waitForIdle()
        compose.onNodeWithTag("rail-peek").assertDoesNotExist()
        said(6).assertIsDisplayed()
    }

    @Test
    fun aSidewaysSwipeOnTheBandDoesNothing() {
        setPage(ConversationState(rows = turns(6)))
        val before = said(6).getUnclippedBoundsInRoot().top

        rail().performTouchInput { swipe(centerLeft, centerLeft.copy(x = centerLeft.x + 200.dp.toPx()), durationMillis = 200) }
        compose.waitForIdle()

        compose.onNodeWithTag("rail-peek").assertDoesNotExist()
        compose.onNodeWithTag("feed-latest").assertDoesNotExist()
        assertEquals(before.value, said(6).getUnclippedBoundsInRoot().top.value, 1f)
    }

    @Test
    fun aScreenReaderCanJumpFromABar() {
        setPage(ConversationState(rows = turns(8)))

        mark(2).performSemanticsAction(SemanticsActions.OnClick)
        compose.waitForIdle()

        said(2).assertIsDisplayed()
        mark(2).assertIsSelected()
    }

    @Test
    fun olderPagesAddBarsWithoutMovingTheList() {
        val rows = turns(8)
        val later = ConversationState(rows = rows.drop(8))
        val all = later.applyHistory(HistoryReply.newBuilder().addAllRows(rows.take(8)).build())
        var shown by mutableStateOf(later.rows)
        compose.setContent { RailOverList(shown) }
        compose.waitForIdle()
        assertEquals(4, marks())
        val before = said(8).getUnclippedBoundsInRoot().top

        compose.runOnIdle { shown = all.rows }
        compose.waitForIdle()

        assertEquals(8, marks())
        assertEquals(before.value, said(8).getUnclippedBoundsInRoot().top.value, 1f)

        // 翻出来的那几轮也归得对:跳到第 2 句,亮的就是它
        mark(2).performSemanticsAction(SemanticsActions.OnClick)
        compose.waitForIdle()
        mark(2).assertIsSelected()
    }

    @Test
    fun aLongHistoryShowsOnlyTheStretchNearWhereYouAre() {
        setPage(ConversationState(rows = turns(150)))

        val shown = marks()
        assertTrue("一百五十条全摆上了:$shown", shown in 20..100)
        mark(150).assertExists()
        mark(1).assertDoesNotExist()
        val band = rail().getUnclippedBoundsInRoot()
        assertTrue((band.bottom - band.top) <= (composerTop() - topBarBottom()) * 0.65f)
    }
}
