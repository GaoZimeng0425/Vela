package com.gaozimeng.vela.android.ui.components

import androidx.compose.animation.core.animate
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import com.gaozimeng.vela.android.ui.theme.PROGRESS_THRESHOLD
import com.gaozimeng.vela.android.ui.theme.velaSpatialSlow
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

/**
 * 从底部拉上来的面板的位置:跟着手走,放手顺着手的速度走完,走到一半按住就停在当下。
 * [progress] 0 = 整块在屏幕底下,1 = 到位;到位了还往上拉的那一点记在 [pulledPast]。
 */
@Stable
internal class SheetState(
    private val scope: CoroutineScope,
    open: Boolean,
) {
    var progress by mutableFloatStateOf(if (open) 1f else 0f)
        private set

    /** 到位以后手又往上走了多远(px);画出来的量要过一遍 [rubber] */
    var pulledPast by mutableFloatStateOf(0f)
        private set

    /** 正往哪儿走 */
    var target = progress
        private set

    var moving by mutableStateOf(false)
        private set

    /** 面板的高(px),由盖着的那一页量;收着时面板不在组合里,不能等它自己量 */
    var height = 0

    /** 手指是不是按在面板上:只有手指带得动面板,列表自己的惯性不算 */
    var touched = false

    /** 没停在到位那一格:放手时要有个去处 */
    val offRest: Boolean get() = progress < 1f || pulledPast > 0f

    private var velocity = 0f
    private var run: Job? = null

    /** 正走到一半:还没到位,或已经在往收起走。弹簧收尾那一小段看着已经到位,不算 */
    val midway: Boolean get() = moving && (progress < 1f || target != 1f)

    /** 手指按住了:停在当下 */
    fun hold() {
        run?.cancel()
        velocity = 0f
    }

    /** 跟着手走(往下是正的),返回用掉了多少。[pastTop] 为假时到位就停,剩下的留给内容去滚 */
    fun drag(
        pixelsDown: Float,
        pastTop: Boolean = true,
    ): Float {
        if (height <= 0) return 0f
        var left = pixelsDown
        if (left > 0f && pulledPast > 0f) {
            val back = minOf(left, pulledPast)
            pulledPast -= back
            left -= back
        }
        val next = progress - left / height
        progress = next.coerceIn(0f, 1f)
        val beyond = (next - 1f).coerceAtLeast(0f) * height
        if (pastTop) pulledPast += beyond
        val unused = if (next > 1f && !pastTop) {
            -beyond
        } else if (next < 0f) {
            -next * height
        } else {
            0f
        }
        return pixelsDown - unused
    }

    /** 放手:连同手的速度往前推一小会儿再判开还是收,返回判的结果 */
    fun release(
        velocityDown: Float,
        wasOpen: Boolean,
    ): Boolean {
        val speed = if (height > 0) -velocityDown / height else 0f
        val reach = progress + speed * FLING_LOOKAHEAD_SECONDS
        val open = reach >= if (wasOpen) KEEP_OPEN_FRACTION else OPEN_FRACTION
        animateTo(if (open) 1f else 0f, speed)
        return open
    }

    fun animateTo(
        to: Float,
        startVelocity: Float = velocity,
    ) {
        run?.cancel()
        target = to
        velocity = startVelocity
        moving = true
        run =
            scope.launch {
                if (pulledPast > 0f) {
                    launch { animate(pulledPast, 0f, animationSpec = velaSpatialSlow()) { value, _ -> pulledPast = value.coerceAtLeast(0f) } }
                }
                animate(progress, to, startVelocity, velaSpatialSlow(PROGRESS_THRESHOLD)) { value, speed ->
                    progress = value.coerceIn(0f, 1f)
                    velocity = speed
                }
                velocity = 0f
                moving = false
            }
    }
}

@Composable
internal fun rememberSheetState(open: Boolean): SheetState {
    val scope = rememberCoroutineScope()
    return remember { SheetState(scope, open) }
}

/** 从收着拖起,过了这么多就开 */
private const val OPEN_FRACTION = 0.25f

/** 开着往下拖,掉到这以下就收 */
private const val KEEP_OPEN_FRACTION = 0.65f

private const val FLING_LOOKAHEAD_SECONDS = 0.15f
