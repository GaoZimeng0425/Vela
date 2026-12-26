package com.gaozimeng.vela.android.ui

import androidx.compose.animation.core.VectorConverter
import androidx.compose.animation.core.animate
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculateCentroid
import androidx.compose.foundation.gestures.calculatePan
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.PointerEvent
import androidx.compose.ui.input.pointer.PointerInputScope
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChange
import androidx.compose.ui.input.pointer.util.VelocityTracker
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.toSize
import com.gaozimeng.vela.android.ui.theme.velaSpatial
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlin.math.abs

/** 大图摆在哪儿:放大了多少、挪到哪儿;没放大时往下拖走了多远 */
@Stable
internal class ZoomState(
    private val scope: CoroutineScope,
) {
    var scale by mutableStateOf(1f)
        private set
    var offset by mutableStateOf(Offset.Zero)
        private set

    /** 往下拖着关的途中 */
    var leaving by mutableStateOf(false)
        private set

    /** 屏幕的高(px) */
    var height = 0f

    private var run: Job? = null

    private val pulled: Float get() = if (leaving && height > 0f) (offset.y / (height * FADE_FRACTION)).coerceIn(0f, 1f) else 0f

    /** 身后的底色还剩几成 */
    val backdrop: Float get() = 1f - pulled

    /** 拖走的途中图略缩小 */
    val shrink: Float get() = 1f - pulled * SHRINK

    val zoomed: Boolean get() = scale > UNZOOMED

    fun hold() {
        run?.cancel()
    }

    /** 双指:[centroid] 是两指中间现在的位置(相对屏幕中心),指头按着的那一点一直在指头底下 */
    fun pinch(
        centroid: Offset,
        pan: Offset,
        zoom: Float,
        screen: Size,
        image: IntSize,
    ) {
        // 拖走的途中落下第二根手指:改成缩放,不再算拖走
        leaving = false
        val next = (scale * zoom).coerceIn(1f, MAX_ZOOM)
        val moved = centroid - (centroid - pan - offset) * (next / scale)
        scale = next
        offset = clampPan(moved, next, screen, image)
    }

    /** 单指:放大着是平移,没放大是拖着走 */
    fun drag(
        pan: Offset,
        screen: Size,
        image: IntSize,
    ) {
        offset = if (zoomed) clampPan(offset + pan, scale, screen, image) else offset + pan
    }

    fun startLeaving() {
        leaving = true
    }

    /** 松手:拖够远或往下甩得够快就接着走出去、关掉,不够就弹回 */
    fun release(
        velocity: Offset,
        fling: Float,
        onDismiss: () -> Unit,
    ) {
        if (!leaving) return
        val flung = velocity.y > fling
        val gone = flung || (offset.y > height * DISMISS_FRACTION && velocity.y > -fling)
        // 出去时接着手的方向;慢慢拖过线的,手没速度,照拖出来的方向
        val heading = if (flung) velocity else offset
        val to = if (gone && heading.y > 0f) offset + heading * (height / heading.y) else Offset.Zero
        var dismissed = false
        // 图一出屏就关,不等弹簧停稳:那一小段弹窗已经看不见,却还挡着底下的点击
        val dismissOnce = {
            if (!dismissed) onDismiss()
            dismissed = true
        }
        run =
            scope.launch {
                animate(Offset.VectorConverter, offset, to, if (gone) velocity else Offset.Zero, velaSpatial()) { value, _ ->
                    offset = value
                    if (gone && value.y >= height) dismissOnce()
                }
                if (gone) dismissOnce() else leaving = false
            }
    }
}

@Composable
internal fun rememberZoomState(): ZoomState {
    val scope = rememberCoroutineScope()
    return remember { ZoomState(scope) }
}

/** 双指缩放到 [MAX_ZOOM] 倍;放大后拖着看,拖不出图外;没放大时往下拖是关 */
@Composable
internal fun Zoomable(
    state: ZoomState,
    image: IntSize,
    onDismiss: () -> Unit,
    modifier: Modifier = Modifier,
    content: @Composable () -> Unit,
) {
    val shown by rememberUpdatedState(image)
    val dismiss by rememberUpdatedState(onDismiss)
    Box(
        modifier
            .fillMaxSize()
            .pointerInput(state) { zoomGestures(state, { shown }, { dismiss() }) }
            .graphicsLayer {
                scaleX = state.scale * state.shrink
                scaleY = state.scale * state.shrink
                translationX = state.offset.x
                translationY = state.offset.y
            },
    ) {
        content()
    }
}

private suspend fun PointerInputScope.zoomGestures(
    state: ZoomState,
    image: () -> IntSize,
    onDismiss: () -> Unit,
) {
    awaitEachGesture {
        val first = awaitFirstDown(requireUnconsumed = false)
        state.height = size.height.toFloat()
        state.hold()
        val tracker = VelocityTracker()
        var travelled = Offset.Zero
        var moving = false
        // 拖走途中又按住:接着拖
        var leaving = state.leaving
        tracker.addPosition(first.uptimeMillis, travelled)
        do {
            val event = awaitPointerEvent()
            val fingers = event.changes.count { it.pressed }
            if (fingers >= 2) {
                leaving = false
                moving = true
                pinch(state, event, image())
            } else {
                val change = event.changes.firstOrNull { it.pressed } ?: continue
                val step = change.positionChange()
                travelled += step
                tracker.addPosition(change.uptimeMillis, travelled)
                if (!moving && travelled.getDistance() > viewConfiguration.touchSlop) {
                    moving = true
                    if (!state.zoomed && travelled.y > 0f && travelled.y >= abs(travelled.x)) leaving = true
                }
                if (leaving) state.startLeaving()
                if (moving && (leaving || state.zoomed)) state.drag(step, size.toSize(), image())
            }
            event.changes.forEach { it.consume() }
        } while (event.changes.any { it.pressed })
        val velocity = tracker.calculateVelocity()
        state.release(Offset(velocity.x, velocity.y), DISMISS_VELOCITY.dp.toPx(), onDismiss)
    }
}

private fun PointerInputScope.pinch(
    state: ZoomState,
    event: PointerEvent,
    image: IntSize,
) {
    val screen = size.toSize()
    val centre = Offset(screen.width / 2, screen.height / 2)
    // 刚落下第二根手指的那一下还没有「上一个位置」
    val centroid = event.calculateCentroid(useCurrent = true)
    if (centroid == Offset.Unspecified) return
    state.pinch(centroid - centre, event.calculatePan(), event.calculateZoom(), screen, image)
}

/** 位移最多到图的边贴着屏幕的边:按图实际画出来的大小([image] 按比例塞进 [screen])算,某一向没超出屏幕就居中 */
internal fun clampPan(
    offset: Offset,
    scale: Float,
    screen: Size,
    image: IntSize,
): Offset {
    val fit = minOf(screen.width / image.width, screen.height / image.height)
    val x = maxOf(0f, (image.width * fit * scale - screen.width) / 2)
    val y = maxOf(0f, (image.height * fit * scale - screen.height) / 2)
    // 加 0f:范围是零时不留下 -0.0
    return Offset(offset.x.coerceIn(-x, x) + 0f, offset.y.coerceIn(-y, y) + 0f)
}

private const val MAX_ZOOM = 4f

/** 缩放到这以内算没放大 */
private const val UNZOOMED = 1.01f

/** 拖过屏高的这么多就关 */
private const val DISMISS_FRACTION = 0.2f

/** 往下甩得比这快就关(dp 每秒) */
private const val DISMISS_VELOCITY = 800

/** 拖到屏高的这么多时底色淡尽 */
private const val FADE_FRACTION = 0.5f

/** 拖到头时图缩掉几成 */
private const val SHRINK = 0.2f
