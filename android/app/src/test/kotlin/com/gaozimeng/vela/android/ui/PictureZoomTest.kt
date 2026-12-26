package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onRoot
import androidx.compose.ui.test.performTouchInput
import androidx.compose.ui.unit.IntSize
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** 看大图的手势:没放大时下拉跟手、拖够了关;放大着是平移;双指以两指中间为准 */
@RunWith(RobolectricTestRunner::class)
@Config(qualifiers = "w360dp-h760dp-port-xhdpi")
class PictureZoomTest {
    @get:Rule
    val compose = createComposeRule()

    private lateinit var state: ZoomState
    private var closed = 0

    private fun show() {
        compose.setContent {
            state = rememberZoomState()
            // 图和屏幕一个比例:放大后四边都拖得动
            Zoomable(state, IntSize(360, 760), onDismiss = { closed += 1 }) {
                Box(Modifier.fillMaxSize().testTag("picture"))
            }
        }
        compose.waitForIdle()
    }

    private fun bounds() = compose.onNodeWithTag("picture").fetchSemanticsNode().boundsInRoot

    private fun pull(
        by: Offset,
        lift: Boolean,
    ) {
        compose.onRoot().performTouchInput {
            down(Offset(360f, 500f))
            repeat(10) { moveBy(by / 10f) }
            if (lift) {
                advanceEventTime(300)
                moveBy(Offset.Zero)
                up()
            }
        }
        compose.waitForIdle()
    }

    @Test
    fun pullingDownFollowsTheFingerShrinksAndFades() {
        show()
        val rest = bounds()
        pull(Offset(100f, 200f), lift = false)

        val now = bounds()
        assertEquals(rest.center.x + 100f, now.center.x, SLOP)
        assertEquals(rest.center.y + 200f, now.center.y, SLOP)
        assertTrue(now.width < rest.width)
        assertTrue(state.backdrop < 1f)
    }

    @Test
    fun aShortPullSpringsBack() {
        show()
        val rest = bounds()
        pull(Offset(0f, 150f), lift = true)

        assertEquals(rest, bounds())
        assertEquals(1f, state.backdrop, 0f)
        assertEquals(0, closed)
    }

    @Test
    fun aLongPullCloses() {
        show()
        pull(Offset(0f, 500f), lift = true)

        assertEquals(1, closed)
    }

    @Test
    fun aQuickFlickCloses() {
        show()
        compose.onRoot().performTouchInput {
            down(Offset(360f, 500f))
            repeat(4) { moveBy(Offset(0f, 40f), delayMillis = 8) }
            up()
        }
        compose.waitForIdle()

        assertEquals(1, closed)
    }

    private fun spread() {
        compose.onRoot().performTouchInput {
            down(0, Offset(160f, 400f))
            down(1, Offset(260f, 400f))
            repeat(10) {
                updatePointerBy(0, Offset(-5f, 0f))
                updatePointerBy(1, Offset(5f, 0f))
                move()
            }
            up(0)
            up(1)
        }
        compose.waitForIdle()
    }

    @Test
    fun pinchingKeepsTheSpotBetweenTheFingersUnderThem() {
        show()
        val rest = bounds()
        val spot = Offset(210f, 400f)
        spread()

        val now = bounds()
        val zoom = now.width / rest.width
        assertTrue("放大了 $zoom", zoom > 1.5f)
        assertEquals(spot.x, now.left + (spot.x - rest.left) * zoom, 4f)
        assertEquals(spot.y, now.top + (spot.y - rest.top) * zoom, 4f)
    }

    @Test
    fun zoomedInPullingDownPansInsteadOfClosing() {
        show()
        spread()
        val zoomed = bounds()
        pull(Offset(0f, 600f), lift = true)

        assertEquals(0, closed)
        assertEquals(zoomed.width, bounds().width, 1f)
        assertTrue(bounds().top > zoomed.top)
    }

    private companion object {
        const val SLOP = 33f
    }
}
