package com.gaozimeng.vela.android.ui

import android.view.HapticFeedbackConstants
import android.view.View
import android.view.ViewGroup
import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composer
import androidx.compose.runtime.CompositionTracer
import androidx.compose.runtime.InternalComposeTracingApi
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.getUnclippedBoundsInRoot
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onAllNodesWithContentDescription
import androidx.compose.ui.test.onAllNodesWithText
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.chat.ConversationState
import com.gaozimeng.vela.android.chat.FeedItem
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.proto.Row
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** 指示条在动的时候:跳到一半列表在长、按住滑、流式写着回复 */
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class MessageRailMotionTest {
    @get:Rule
    val compose = createAndroidComposeRule<ComponentActivity>()

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    private var feed by mutableStateOf<List<FeedItem>>(emptyList())
    private var topClear by mutableStateOf(0.dp)

    @After
    fun tearDown() {
        scope.cancel()
    }

    private fun turns(
        count: Int,
        reply: String = "回复写得长一些才翻得动。".repeat(12),
    ): List<Row> = (1L..count).flatMap { listOf(saidRow(it * 10, "第 $it 问"), replyRow(it * 10 + 1, reply, turnId = it * 10)) }

    /** 只有列表与指示条:行与顶上的留白由测试直接换 */
    private fun setList(rows: List<Row>) {
        feed = rows.map { FeedItem.RowItem(it) }
        compose.setContent {
            val scroll = rememberFeedScroll()
            val jumps = rememberCoroutineScope()
            Box(Modifier.fillMaxSize()) {
                FeedList(
                    scroll = scroll,
                    feed = feed,
                    more = false,
                    topClear = topClear,
                    bottomClear = 0.dp,
                    onLoadOlder = {},
                    onToggle = {},
                    onDismissNotice = {},
                    onResend = {},
                    onDiscard = {},
                    modifier = Modifier.fillMaxSize(),
                )
                MessageRail(
                    scroll = scroll,
                    feed = feed,
                    onJump = { jumps.launch { scroll.jumpTo(it) } },
                    modifier = Modifier.fillMaxSize().padding(top = topClear),
                )
            }
        }
        compose.waitForIdle()
    }

    private fun setPage(rows: List<Row>) {
        val chat = chatWith(scope, ConversationState(rows = rows))
        compose.setContent { ChatScreen(chat = chat, linkState = LinkState.Unpaired, macName = "测试的 Mac", onOpenStatus = {}) }
        compose.waitForIdle()
    }

    private fun mark(n: Int) = compose.onNodeWithContentDescription("跳到:第 $n 问")

    private fun shownMarks(): List<String> =
        compose.onAllNodesWithContentDescription("跳到:", substring = true).fetchSemanticsNodes().map { it.config.toString() }

    private fun rail() = compose.onNodeWithTag("message-rail")

    private fun top(n: Int): Dp = compose.onNodeWithText("第 $n 问").getUnclippedBoundsInRoot().top

    private fun frames(count: Int) = repeat(count) { compose.mainClock.advanceTimeByFrame() }

    /** 点下第 [n] 条,时钟停着走 [before] 帧 */
    private fun startJump(
        n: Int,
        before: Int,
    ) {
        compose.mainClock.autoAdvance = false
        mark(n).performSemanticsAction(SemanticsActions.OnClick)
        frames(before)
    }

    private fun finish() {
        compose.mainClock.autoAdvance = true
        compose.waitForIdle()
    }

    private fun append(count: Int) {
        compose.runOnUiThread { feed = feed + (1L..count).map { FeedItem.RowItem(replyRow(9_000 + it, "跳到一半来的第 $it 行。")) } }
    }

    private val framesToGetClose = 20

    /** 停在顶上时那句话的字离可视区顶多远:两轮之间的空加气泡内边 */
    private val atTop = 28f

    @Test
    fun oneRowArrivingMidJumpStillLandsOnTheTarget() {
        setList(turns(8))

        startJump(2, before = 4)
        append(1)
        finish()

        assertEquals(atTop, top(2).value, 2f)
        mark(2).assertIsSelected()
    }

    @Test
    fun severalRowsArrivingMidJumpStillLandOnTheTarget() {
        setList(turns(8))

        startJump(2, before = 4)
        append(3)
        finish()

        assertEquals(atTop, top(2).value, 2f)
        mark(2).assertIsSelected()
    }

    /** 刚起步、离底还近的时候来了新行:跳转不许被「跟底」抢走 */
    @Test
    fun aRowArrivingJustAsTheJumpStartsDoesNotPullBackToTheBottom() {
        setList(turns(12, reply = "好。"))

        startJump(6, before = 1)
        append(1)
        finish()

        assertEquals(atTop, top(6).value, 2f)
    }

    /** 跳到一半顶上的留白变了(键盘、放行卡):走完一段还差的补上 */
    @Test
    fun theTopMovingMidJumpIsCorrected() {
        setList(turns(8))

        startJump(2, before = 4)
        compose.runOnUiThread { topClear = 100.dp }
        finish()

        assertEquals(atTop + 100, top(2).value, 2f)
    }

    @Test
    fun aFarTargetIsBroughtCloseAndOnlyTheLastStretchIsAnimated() {
        setList(turns(30))

        startJump(2, before = 0)
        // 整段一路滚过去的话,这几帧还到不了它跟前
        var seen = 0
        while (compose.onAllNodesWithText("第 2 问").fetchSemanticsNodes().isEmpty() && seen < framesToGetClose) {
            frames(1)
            seen += 1
        }
        val onTheWay = top(2)
        finish()

        assertNotEquals("一下就摆到了,没有走最后一段", top(2).value, onTheWay.value, 8f)
    }

    /** 点一下最末那一轮(本来就在屏上、动不了):之后来的新内容照样跟着走 */
    @Test
    fun tappingTheLastOneAtTheBottomKeepsFollowing() {
        setList(turns(5) + saidRow(90, "第 6 问") + replyRow(91, "好。", turnId = 90))

        mark(6).performSemanticsAction(SemanticsActions.OnClick)
        compose.waitForIdle()
        append(1)
        compose.waitForIdle()

        val screen = compose.onNodeWithText("好。").getUnclippedBoundsInRoot()
        val added = compose.onNodeWithText("跳到一半来的第 1 行。").getUnclippedBoundsInRoot()
        assertTrue("新来的那行没跟上:$added", added.bottom <= 760.dp && added.top >= screen.bottom)
    }

    /** 离底不到一屏边距、又已经停在顶上的那一条,再点一下一步也不用滚:之后来的新内容照样跟着走 */
    @Test
    fun tappingWhatIsAlreadyInPlaceNearTheBottomKeepsFollowing() {
        setList(turns(6))
        // 让最后那一轮比可视区高出 20dp:跳过去只挪这么一点,仍算停在底
        topClear = top(6) - atTop.dp + 20.dp
        compose.waitForIdle()

        repeat(2) {
            mark(6).performSemanticsAction(SemanticsActions.OnClick)
            compose.waitForIdle()
        }
        append(1)
        compose.waitForIdle()

        val added = compose.onNodeWithText("跳到一半来的第 1 行。").getUnclippedBoundsInRoot()
        assertTrue("新来的那行没跟上:$added", added.bottom <= 760.dp)
    }

    @Test
    fun theStretchStaysPutWhileYouSlideWithinIt() {
        setPage(turns(150, reply = "好。"))
        val before = shownMarks().map { it.substringAfter("跳到:").substringBefore("问") }

        rail().performTouchInput {
            down(topCenter.copy(y = 1.dp.toPx()))
            moveTo(topCenter.copy(y = 61.dp.toPx()))
        }
        compose.waitForIdle()
        rail().performTouchInput { moveTo(topCenter.copy(y = 121.dp.toPx())) }
        compose.waitForIdle()

        assertEquals(before, shownMarks().map { it.substringAfter("跳到:").substringBefore("问") })

        // 滑出带外:这一段跟着往前走
        rail().performTouchInput { moveTo(topCenter.copy(y = -60.dp.toPx())) }
        compose.waitForIdle()
        assertNotEquals(before, shownMarks().map { it.substringAfter("跳到:").substringBefore("问") })
        rail().performTouchInput { cancel() }
    }

    @Test
    fun theEndWithMoreBeyondItFadesOut() {
        setPage(turns(150, reply = "好。"))
        val band = rail().getUnclippedBoundsInRoot()
        val page = compose.runOnIdle { compose.activity.drawPage() }
        val density = compose.density.density

        fun brightness(position: Int): Int {
            val y = band.top.value + position * 6f
            return page.brightest(Rect(0f, y * density, 12 * density, (y + 6f) * density))
        }

        val shown = shownMarks().size
        assertTrue("靠边那条没有淡下去:${brightness(0)} / ${brightness(shown / 2)}", brightness(0) * 2 < brightness(shown / 2))
    }

    private fun composeView(): View = (compose.activity.findViewById<ViewGroup>(android.R.id.content).getChildAt(0) as ViewGroup).getChildAt(0)

    @Test
    fun eachNewSentenceUnderTheFingerTicks() {
        setPage(turns(6))
        val view = composeView()
        rail().performTouchInput {
            down(topCenter.copy(y = 1.dp.toPx()))
            moveTo(topCenter.copy(y = 22.dp.toPx()))
        }
        compose.waitForIdle()

        // 盖掉上一次的记录:同一句里挪动不震,换一句才震
        compose.runOnUiThread { view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS) }
        rail().performTouchInput { moveTo(topCenter.copy(y = 23.dp.toPx())) }
        assertEquals(HapticFeedbackConstants.LONG_PRESS, shadowOf(view).lastHapticFeedbackPerformed())
        rail().performTouchInput { moveTo(topCenter.copy(y = 30.dp.toPx())) }
        assertEquals(HapticFeedbackConstants.CONTEXT_CLICK, shadowOf(view).lastHapticFeedbackPerformed())
        rail().performTouchInput { cancel() }
    }

    @Test
    fun theBarsAreHiddenFromScreenReadersWhileThePickerIsOpen() {
        setPage(turns(6))

        compose.onNodeWithTag("composer-chip").performClick()
        compose.waitForIdle()

        assertEquals(emptyList<String>(), shownMarks())
    }

    /** 正在写的回复每来一段列表都换一份:指示条上的话没变,短横线一条都不重组 */
    @OptIn(InternalComposeTracingApi::class)
    @Test
    fun aGrowingDraftDoesNotRecomposeTheBars() {
        val rows = turns(30, reply = "好。").map { FeedItem.RowItem(it) }
        setList(emptyList())
        var composed = 0
        var tracing = true
        Composer.setTracer(
            object : CompositionTracer {
                override fun isTraceInProgress() = tracing

                override fun traceEventStart(
                    key: Int,
                    dirty1: Int,
                    dirty2: Int,
                    info: String,
                ) {
                    if (".RailBar (" in info) composed += 1
                }

                override fun traceEventEnd() {}
            },
        )
        try {
            compose.runOnUiThread { feed = rows + FeedItem.Draft("起头") }
            compose.waitForIdle()
            // 数得到东西,下面的零才算数
            assertTrue("一条都没数到", composed >= 30)

            composed = 0
            repeat(10) { n ->
                compose.runOnUiThread { feed = rows + FeedItem.Draft("起头" + "接着写。".repeat(n + 1)) }
                compose.waitForIdle()
            }
            assertEquals(0, composed)
        } finally {
            tracing = false
        }
    }
}
