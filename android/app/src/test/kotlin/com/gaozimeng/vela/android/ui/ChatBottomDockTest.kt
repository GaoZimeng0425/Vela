package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.test.hasScrollAction
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.theme.ScrimFade
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import kotlin.math.roundToInt

/**
 * 对话页底部那一叠在键盘弹出时的样子(2026-12-23 用户报「键盘弹出时输入条上滑了很长一段距离」):
 * 输入条贴着键盘,键盘的高度只垫一次;键盘开着、放行卡又多的时候输入条不被挤扁,放行卡在剩下的高度里滚。
 * 键盘让出的那一段在这里用定值给([ChatBottomDock] 的 bottomInset),不依赖系统;
 * 屏幕取截图基线用的那一台(360 × 760dp),数字才对得上。
 */
@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class ChatBottomDockTest {
    @get:Rule
    val compose = createComposeRule()

    /**
     * 画上底部那一叠:底下是留白的页,输入条 [inputHeight] 高,上面是 [cards] 张放行卡
     */
    private fun setDock(
        keyboard: Dp,
        cards: Int,
        inputHeight: Dp = INPUT,
    ): Int {
        var reportedHeight = -1
        compose.setContent {
            Box(
                Modifier
                    .fillMaxSize()
                    .background(Color.Black),
            ) {
                ChatBottomDock(
                    onHeight = { reportedHeight = it },
                    bottomInset = WindowInsets(0.dp, 0.dp, 0.dp, keyboard),
                    modifier =
                    Modifier
                        .align(Alignment.BottomCenter)
                        .fillMaxWidth(),
                    approvals = {
                        Column {
                            repeat(cards) { index ->
                                Box(
                                    Modifier
                                        .fillMaxWidth()
                                        .height(CARD_HEIGHT)
                                        .testTag("card-$index"),
                                )
                            }
                        }
                    },
                    input = {
                        Box(
                            Modifier
                                .fillMaxWidth()
                                .height(inputHeight)
                                .testTag("input"),
                        )
                    },
                )
            }
        }
        compose.waitForIdle()
        return reportedHeight
    }

    private fun px(dp: Dp): Int = with(compose.density) { dp.roundToPx() }

    private fun rootHeightPx(): Int = compose.onRoot().fetchSemanticsNode().size.height

    /** 一个节点自己的高度(没被裁过的布局高度) */
    private fun heightPx(tag: String): Int = compose.onNodeWithTag(tag).fetchSemanticsNode().size.height

    /** 一个节点的底边离整块根的底边多远 */
    private fun gapBelowPx(tag: String): Int {
        val rootBottom = compose.onRoot().fetchSemanticsNode().boundsInRoot.bottom
        val bottom = compose.onNodeWithTag(tag).fetchSemanticsNode().boundsInRoot.bottom
        return (rootBottom - bottom).roundToInt()
    }

    /** 放行那一叠看得见的那一扇窗有多高、还能往下滚多少 */
    private fun approvalViewport(): Pair<Int, Float> {
        val node = compose.onNode(hasScrollAction()).fetchSemanticsNode()
        return node.size.height to node.config[SemanticsProperties.VerticalScrollAxisRange].maxValue()
    }

    @Test
    fun keyboardLiftsTheInputBarByExactlyTheKeyboard() {
        val reported = setDock(keyboard = KEYBOARD, cards = 0)

        // 输入条贴着键盘:底边离屏幕底正好一个键盘的高度(只垫一次,不是两倍)
        assertEquals(px(KEYBOARD), gapBelowPx("input"))
        // 输入条自己还是那么高;报给列表的高度多外沿那一段渐变,不含键盘那一段
        assertEquals(px(INPUT), heightPx("input"))
        assertEquals(px(INPUT) + px(ScrimFade), reported)
    }

    @Test
    fun manyApprovalsNeverSqueezeTheInputBarWhileKeyboardIsOpen() {
        setDock(keyboard = KEYBOARD, cards = 3)

        assertEquals(px(INPUT), heightPx("input"))
        assertEquals(px(KEYBOARD), gapBelowPx("input"))

        // 放行卡只用剩下的高度(整叠 660dp 放不下):那一扇窗就是剩下的一块,放不下的在里面滚
        val (viewport, scrollRange) = approvalViewport()
        assertEquals((rootHeightPx() - px(KEYBOARD) - px(INPUT) - px(ScrimFade)).toFloat(), viewport.toFloat(), 2f)
        assertTrue("放不下时要能滚,可滚的量是 $scrollRange", scrollRange > 0f)
    }

    @Test
    fun manyApprovalsNeverSqueezeTheInputBarWithoutKeyboard() {
        // 四张 880dp,比屏幕去掉输入条还高
        setDock(keyboard = 0.dp, cards = 4)

        assertEquals(0, gapBelowPx("input"))
        assertEquals(px(INPUT), heightPx("input"))

        val (viewport, scrollRange) = approvalViewport()
        assertEquals((rootHeightPx() - px(INPUT) - px(ScrimFade)).toFloat(), viewport.toFloat(), 2f)
        assertTrue(scrollRange > 0f)
    }

    @Test
    fun shortApprovalStackTakesOnlyWhatItNeeds() {
        val reported = setDock(keyboard = KEYBOARD, cards = 1)

        assertEquals(px(KEYBOARD), gapBelowPx("input"))
        val (viewport, scrollRange) = approvalViewport()
        assertEquals(px(CARD_HEIGHT).toFloat(), viewport.toFloat(), 2f)
        assertEquals(0f, scrollRange, 0f)
        // 报给列表的是卡加输入条的实高,再加外沿那一小段渐变
        assertEquals(px(CARD_HEIGHT) + px(INPUT) + px(ScrimFade), reported)
    }

    private companion object {
        /** 一块常见的键盘(带候选栏)让出的高度 */
        val KEYBOARD = 300.dp

        /** 一张放行卡大概的高度(徽标、问的话、三个按钮、剩余时间) */
        val CARD_HEIGHT = 220.dp

        /** 输入条连上下留白大概的高度 */
        val INPUT = 80.dp
    }
}
