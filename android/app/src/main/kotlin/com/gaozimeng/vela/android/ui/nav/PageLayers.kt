package com.gaozimeng.vela.android.ui.nav

import androidx.compose.animation.core.animate
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.gaozimeng.vela.android.ui.theme.PROGRESS_THRESHOLD
import com.gaozimeng.vela.android.ui.theme.velaEffects
import com.gaozimeng.vela.android.ui.theme.velaSpatialSlow
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

/** 一页怎么进来 */
enum class PageMotion {
    /** 垫在最底下的那一页:不动,换了就换了 */
    Base,

    /** 次级页:从右边滑进来,盖在底下那页上;往右拖可以拖回去 */
    Slide,

    /** 扫码页:淡进淡出 */
    Fade,
}

/** 一叠页里的一张;[key] 相同就是同一页 */
data class StackedPage<T>(
    val key: String,
    val motion: PageMotion,
    val page: T,
)

/** 屏幕上的一层:哪一页、进来了多少、是不是正在退场 */
@Stable
internal class PageLayer<T>(
    val key: String,
    val motion: PageMotion,
    page: T,
    settled: Boolean,
) {
    var page by mutableStateOf(page)

    /** 进来了多少:0 = 还在屏外(或全透明),1 = 到位 */
    var progress by mutableFloatStateOf(if (settled) 1f else 0f)
        private set

    /** 已经不在那条路上,正在退场;走完就撤掉 */
    var leaving by mutableStateOf(false)

    private val spring = if (motion == PageMotion.Fade) velaEffects() else velaSpatialSlow(PROGRESS_THRESHOLD)
    private var velocity = 0f
    private var run: Job? = null

    /** 从当下的位置走到 [target];没另给速度就带着当下的速度(进到一半按返回就是这样接上的) */
    fun settle(
        scope: CoroutineScope,
        target: Float,
        startVelocity: Float = velocity,
        onArrived: suspend () -> Unit = {},
    ) {
        run?.cancel()
        velocity = startVelocity
        run =
            scope.launch {
                animate(progress, target, startVelocity, spring) { value, speed ->
                    // 弹簧会过头一点点:过了头页的另一边会露出一条缝,到边就停在边上
                    progress = value.coerceIn(0f, 1f)
                    velocity = speed
                }
                velocity = 0f
                onArrived()
            }
    }

    /** 手指按住了:停在当下 */
    fun hold() {
        run?.cancel()
        velocity = 0f
    }

    /** 跟着手走([fraction] 是占整页宽的多少,往回拖是正的) */
    fun dragBack(fraction: Float) {
        progress = (progress - fraction).coerceIn(0f, 1f)
    }
}

/** 屏幕上的那几层,底下的在前;[sync] 照新的一叠页增减,该动的动起来 */
@Stable
internal class PageLayers<T>(initial: List<StackedPage<T>>) {
    val all = mutableStateListOf<PageLayer<T>>().apply { addAll(initial.map { it.layer(settled = true) }) }

    /** 现在归谁响应:最上面那张没在退场的 */
    val top: PageLayer<T>? get() = all.lastOrNull { !it.leaving }

    fun sync(
        pages: List<StackedPage<T>>,
        scope: CoroutineScope,
    ) {
        val known = all.associateBy { it.key }
        val fresh = pages.filter { it.key !in known }
        val staying =
            pages.mapNotNull { stacked ->
                known[stacked.key]?.also {
                    it.page = stacked.page
                    it.leaving = false
                }
            }
        val wanted = pages.map { it.key }.toSet()
        val leaving = all.filter { it.key !in wanted && it.motion != PageMotion.Base }
        val bases = fresh.filter { it.motion == PageMotion.Base }.map { it.layer(settled = true) }
        val entering = fresh.filter { it.motion != PageMotion.Base }.map { it.layer(settled = false) }
        val next = bases + staying + leaving + entering
        // 退场的里面,上面有到位的页盖着的看不见,不用陪着走一遍(一下退两页时只滑最上面那张)
        val visible = next.filterIndexed { index, layer -> layer !in leaving || next.drop(index + 1).none { it.progress >= 1f } }
        if (visible.map { it.key } != all.map { it.key }) {
            all.clear()
            all.addAll(visible)
        }
        for (layer in visible) {
            when {
                layer in leaving -> {
                    layer.leaving = true
                    layer.settle(scope, target = 0f) { all.remove(layer) }
                }

                layer.progress < 1f -> layer.settle(scope, target = 1f)
            }
        }
    }

    private fun StackedPage<T>.layer(settled: Boolean) = PageLayer(key, motion, page, settled)
}
