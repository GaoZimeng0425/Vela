package com.gaozimeng.vela.android.ui.nav

import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material3.Text
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.MotionDurationScale
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import kotlin.math.abs

/** 换页的几条规矩:被盖住的不存在、半路能折返、往右拖回去、横着滚的先拿到手势、关了动画直接到位 */
@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class PageStackTest {
    @get:Rule
    val compose = createComposeRule()

    private var pages by mutableStateOf(listOf(base))
    private var baseTaps = 0

    /** 上面那页现在在哪儿(跟着滑动走的位置,不是排版的位置);退场时它对读屏已经不存在,到没合并的树里找 */
    private val x get() = compose.onNodeWithTag("page", useUnmergedTree = true).fetchSemanticsNode().positionInRoot.x

    private fun show() {
        compose.setContent {
            VelaTheme {
                PageStack(pages = pages, onBack = { pages = pages.dropLast(1) }) { page, _ ->
                    if (page == "底下") {
                        Box(Modifier.fillMaxSize().clickable { baseTaps += 1 }) { Text("底下") }
                    } else {
                        Column(Modifier.fillMaxSize().testTag("page")) {
                            Text(page)
                            Box(Modifier.testTag("wide").width(200.dp).height(80.dp).horizontalScroll(rememberScrollState())) {
                                Box(Modifier.width(900.dp).height(80.dp))
                            }
                        }
                    }
                }
            }
        }
        compose.waitForIdle()
    }

    /** 停着时钟换页:先让组合看见新的一叠 */
    private fun go(vararg stack: StackedPage<String>) {
        compose.runOnUiThread { pages = stack.toList() }
        compose.waitForIdle()
    }

    private val width get() = compose.onRoot().fetchSemanticsNode().size.width.toFloat()

    /** 从 [from] 起往右拖过整页宽的 [fraction],慢慢放手 */
    private fun drag(
        fraction: Float,
        from: Offset = Offset(100f, 900f),
    ) = compose.onRoot().performTouchInput {
        down(from)
        val steps = 20
        repeat(steps) {
            advanceEventTime(16)
            moveBy(Offset(fraction * width / steps, 0f))
        }
        advanceEventTime(500)
        move()
        up()
    }

    @Test
    fun aCoveredPageIsGoneForTheScreenReaderAndTheFinger() {
        show()
        pages = listOf(base, over)
        compose.waitForIdle()

        compose.onNodeWithText("底下").assertDoesNotExist()
        compose.onNodeWithText("上面").assertIsDisplayed()
        compose.onRoot().performTouchInput {
            down(Offset(300f, 1_200f))
            up()
        }
        compose.waitForIdle()
        assertEquals(0, baseTaps)
    }

    @Test
    fun turningBackHalfwayStartsFromWhereItIs() {
        show()
        compose.mainClock.autoAdvance = false
        go(base, over)
        compose.mainClock.advanceTimeBy(120)
        val halfway = x
        assertTrue("进到一半:$halfway", halfway > 0f && halfway < width)

        go(base)
        compose.mainClock.advanceTimeBy(32)
        assertTrue("折返时跳了:$halfway → $x", abs(x - halfway) < width * 0.2f)

        compose.mainClock.autoAdvance = true
        compose.waitForIdle()
        compose.onNodeWithText("上面").assertDoesNotExist()
        compose.onNodeWithText("底下").assertIsDisplayed()
    }

    @Test
    fun draggingPastAThirdGoesBack() {
        show()
        pages = listOf(base, over)
        compose.waitForIdle()
        drag(0.5f)
        compose.waitForIdle()
        assertEquals(listOf(base), pages)
        compose.onNodeWithText("底下").assertIsDisplayed()
    }

    @Test
    fun aShortDragSpringsBack() {
        show()
        pages = listOf(base, over)
        compose.waitForIdle()
        drag(0.2f)
        compose.waitForIdle()
        assertEquals(listOf(base, over), pages)
        assertEquals(0f, x, 0.5f)
    }

    /** 按住拖到一半,手还没松 */
    private fun dragAndHold(fraction: Float) =
        compose.onRoot().performTouchInput {
            down(Offset(100f, 900f))
            repeat(20) {
                advanceEventTime(16)
                moveBy(Offset(fraction * width / 20, 0f))
            }
        }

    @Test
    fun theBackKeyDuringADragGoesBackJustOnce() {
        show()
        go(base, over, further)
        dragAndHold(0.5f)
        // 手还按着,系统的返回键先退了一页
        go(base, over)
        compose.onRoot().performTouchInput { up() }
        compose.waitForIdle()

        assertEquals(listOf(base, over), pages)
        compose.onNodeWithText("上面").assertIsDisplayed()
        compose.onNodeWithText("再上面").assertDoesNotExist()
    }

    @Test
    fun theBackKeyDuringADragDoesNotLeaveThePageStuck() {
        show()
        go(base, over)
        dragAndHold(0.5f)
        go(base)
        compose.onRoot().performTouchInput { up() }
        compose.waitForIdle()

        // 退场的那页真的撤掉了,底下那页接得到手指
        compose.onNodeWithText("上面", useUnmergedTree = true).assertDoesNotExist()
        compose.onRoot().performTouchInput {
            down(Offset(300f, 1_200f))
            up()
        }
        compose.waitForIdle()
        assertEquals(1, baseTaps)
    }

    @Test
    fun aPageOpenedDuringADragStays() {
        show()
        go(base, over)
        dragAndHold(0.5f)
        go(base, over, further)
        compose.onRoot().performTouchInput { up() }
        compose.waitForIdle()

        assertEquals(listOf(base, over, further), pages)
        compose.onNodeWithText("再上面").assertIsDisplayed()
    }

    @Test
    fun aSidewaysScrollerKeepsItsOwnDrag() {
        show()
        pages = listOf(base, over)
        compose.waitForIdle()
        // 先把它往左滚开,再往右拖:它还滚得动,页不动
        compose.onNodeWithTag("wide").performTouchInput {
            down(center)
            repeat(10) {
                advanceEventTime(16)
                moveBy(Offset(-30f, 0f))
            }
            advanceEventTime(300)
            move()
            up()
        }
        compose.waitForIdle()
        compose.onNodeWithTag("wide").performTouchInput {
            down(Offset(20f, 20f))
            repeat(10) {
                advanceEventTime(16)
                moveBy(Offset(25f, 0f))
            }
        }
        compose.waitForIdle()
        assertEquals(0f, x, 0.5f)
        compose.onNodeWithTag("wide").performTouchInput { up() }
    }

    private companion object {
        val base = StackedPage("base", PageMotion.Base, "底下")
        val over = StackedPage("over", PageMotion.Slide, "上面")
        val further = StackedPage("further", PageMotion.Slide, "再上面")
    }
}

/** 系统关了动画:换页直接到位 */
@OptIn(ExperimentalTestApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class PageStackWithoutMotionTest {
    @get:Rule
    val compose =
        createComposeRule(
            effectContext =
            object : MotionDurationScale {
                override val scaleFactor = 0f
            },
        )

    @Test
    fun pagesArriveAtOnce() {
        var pages by mutableStateOf(listOf(StackedPage("base", PageMotion.Base, "底下")))
        compose.setContent {
            VelaTheme {
                PageStack(pages = pages, onBack = {}) { page, _ ->
                    Text(page, Modifier.testTag(page))
                }
            }
        }
        compose.waitForIdle()
        compose.mainClock.autoAdvance = false
        compose.runOnUiThread { pages = pages + StackedPage("over", PageMotion.Slide, "上面") }
        compose.waitForIdle()
        compose.mainClock.advanceTimeBy(64)
        assertEquals(0f, compose.onNodeWithTag("上面").fetchSemanticsNode().positionInRoot.x, 0.5f)
    }
}
