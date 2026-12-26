package com.gaozimeng.vela.android.ui

import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.unit.IntSize
import org.junit.Assert.assertEquals
import org.junit.Test

/** 大图放大后能拖多远:按图实际画出来的那块算,拖不出屏幕 */
class PictureViewerTest {
    private val screen = Size(1000f, 2000f)

    /** 横图铺满宽:画出来 1000×500 */
    private val wide = IntSize(400, 200)

    @Test
    fun aPictureSmallerThanTheScreenStaysCentredOnThatAxis() {
        assertEquals(Offset.Zero, clampPan(Offset(300f, 900f), 1f, screen, wide))
        // 放大两倍:宽 2000、高 1000,只能左右拖
        assertEquals(Offset(500f, 0f), clampPan(Offset(900f, 900f), 2f, screen, wide))
        assertEquals(Offset(-500f, 0f), clampPan(Offset(-900f, -900f), 2f, screen, wide))
    }

    @Test
    fun zoomedPastTheScreenItStopsAtTheEdge() {
        // 放大 8 倍(高 4000):上下各 1000
        assertEquals(Offset(100f, 1000f), clampPan(Offset(100f, 5000f), 8f, screen, wide))
        // 竖图铺满高:画出来 500×2000,放大两倍宽 1000,左右不动
        assertEquals(Offset(0f, 1000f), clampPan(Offset(50f, 5000f), 2f, screen, IntSize(100, 400)))
    }

    @Test
    fun zoomingBackOutPullsItInside() {
        val far = clampPan(Offset(1500f, 0f), 4f, screen, wide)

        assertEquals(Offset(500f, 0f), clampPan(far, 2f, screen, wide))
    }
}
