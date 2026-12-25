package com.gaozimeng.vela.android.ui.nav

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.draggable
import androidx.compose.foundation.gestures.rememberDraggableState
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.semantics.clearAndSetSemantics
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.VelaColors
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay

/**
 * 一叠页:最底下那页(对话页)一直在,次级页盖在它上面(docs/design/chat-window.md「手机上的对话页」的「换页」)。
 *
 * - **不销毁**:被盖住的页照样留在组合里,打到一半的字、翻到的位置、展开的轮都在;只是不画、读屏念不到、不接触摸。
 * - **换页**:次级页从右边滑进来,底下那页跟着退一小段并压暗;返回照原路滑出去。弹簧见 [NavMotion],走到一半换方向
 *   从当下的位置接着走。扫码页淡进淡出([PageMotion.Fade])。
 * - **拖回去**:在次级页上往右拖,页跟着手走;放手时拖过 [BACK_FRACTION](连同手的速度往前推一小会儿)就回去,不到就弹回来。
 *   系统的返回手势占着屏幕最外沿,所以整页都能拖:竖着滚的列表、横着滚的代码块先拿到手势,它们不要的才归这里。
 *
 * [pages] 底下的在前;[onBack] 退一页(返回键与拖回去都走它);[content] 画一页,第二个参数说它是不是最上面那页。
 */
@Composable
internal fun <T> PageStack(
    pages: List<StackedPage<T>>,
    onBack: () -> Unit,
    modifier: Modifier = Modifier,
    content: @Composable (page: T, onTop: Boolean) -> Unit,
) {
    val scope = rememberCoroutineScope()
    val layers = remember { PageLayers(pages) }
    val back by rememberUpdatedState(onBack)
    LaunchedEffect(pages) { layers.sync(pages, scope) }

    // 换了页就退出编辑:键盘收起,草稿留在输入框里
    val focus = LocalFocusManager.current
    val topKey = pages.last().key
    val firstKey = remember { topKey }
    LaunchedEffect(topKey) {
        if (topKey != firstKey) focus.clearFocus()
    }

    var width by remember { mutableIntStateOf(0) }
    Box(
        modifier
            .fillMaxSize()
            .background(VelaColors.backdrop)
            .onSizeChanged { width = it.width },
    ) {
        layers.all.forEachIndexed { index, layer ->
            key(layer.key) {
                val onTop = layer === layers.top
                PageLayerView(
                    layer = layer,
                    above = { layers.all.drop(index + 1) },
                    onTop = onTop,
                    drag =
                    Modifier.draggable(
                        state =
                        rememberDraggableState { delta ->
                            if (width > 0 && layer === layers.top) layer.dragBack(delta / width)
                        },
                        orientation = Orientation.Horizontal,
                        enabled = onTop && layer.motion == PageMotion.Slide,
                        onDragStarted = { layer.hold() },
                        onDragStopped = { velocity ->
                            val speed = if (width > 0) velocity / width else 0f
                            layers.release(layer, speed, scope) { back() }
                        },
                    ),
                    content = { content(layer.page, onTop) },
                )
                // 排在最底下那页之后登记:对话页自己的返回(收命令弹窗、退出编辑)比它早登记,被盖住时轮不到;
                // 次级页自己的(收起一步的全文)比它晚,先轮到
                if (index == 0) BackHandler(enabled = pages.size > 1) { back() }
            }
        }
    }
}

/**
 * 放手(或者拖到一半被打断):拖过线就退一页,不到就弹回来,[speed] 是手的速度(每秒几个整页宽)。
 * 拖着的时候这一页已经不在最上面了(按了返回键正在退场、或者又开了一页),这一下就不归它管:
 * 它该往哪儿走由 [PageLayers.sync] 定了,再动它会把退场打断在半路,或者多退一页。
 */
private fun <T> PageLayers<T>.release(
    layer: PageLayer<T>,
    speed: Float,
    scope: CoroutineScope,
    back: () -> Unit,
) {
    if (layer !== top) return
    val reach = (1f - layer.progress) + speed * FLING_LOOKAHEAD_SECONDS
    if (reach <= BACK_FRACTION) {
        layer.settle(scope, target = 1f, startVelocity = -speed)
        return
    }
    // 接着手的速度往外走,同时退一页;过一会儿还没退成(那一页不让退)就回来
    layer.settle(scope, target = 0f, startVelocity = -speed) {
        delay(BACK_REFUSED_MS)
        if (!layer.leaving) layer.settle(scope, target = 1f)
    }
    back()
}

/** 一层:外面一圈不动,接手势、挡触摸;里面那一块才是跟着进度走的页 */
@Composable
private fun <T> PageLayerView(
    layer: PageLayer<T>,
    above: () -> List<PageLayer<T>>,
    onTop: Boolean,
    drag: Modifier,
    content: @Composable () -> Unit,
) {
    // 上面有到位的页:一点都看不见,不画
    val layersAbove by rememberUpdatedState(above)
    val covered by remember(layer) { derivedStateOf { layersAbove().any { it.progress >= 1f } } }
    // 拖动的手势放在外面这一层:它不跟着页移动,量到的手的位移才是真的
    Box(
        Modifier
            .fillMaxSize()
            .then(if (onTop) Modifier else Modifier.swallowTouches().clearAndSetSemantics {})
            .then(drag),
    ) {
        Box(
            Modifier
                .fillMaxSize()
                .graphicsLayer {
                    val slideOver = above().firstOrNull()?.takeIf { it.motion == PageMotion.Slide }?.progress ?: 0f
                    val entering = if (layer.motion == PageMotion.Slide) (1f - layer.progress) * size.width else 0f
                    translationX = entering - slideOver * BENEATH_SHIFT * size.width
                    alpha = if (layer.motion == PageMotion.Fade) layer.progress else 1f
                }
                .drawWithContent {
                    if (covered) return@drawWithContent
                    drawContent()
                    val slideOver = above().firstOrNull()?.takeIf { it.motion == PageMotion.Slide }?.progress ?: 0f
                    if (slideOver > 0f) drawRect(VelaColors.backdrop, alpha = slideOver * BENEATH_DIM)
                    // 页与底下都是黑的:滑着的时候左边画一道细边,看得出是哪一张在动
                    if (layer.motion == PageMotion.Slide && layer.progress < 1f) {
                        val x = Hairline.toPx() / 2
                        drawLine(VelaColors.glassEdge, Offset(x, 0f), Offset(x, size.height), Hairline.toPx())
                    }
                }
                .background(VelaColors.backdrop),
        ) { content() }
    }
}

/** 这一层与它里面的都不接触摸:在往下分发之前就把触摸收掉 */
private fun Modifier.swallowTouches(): Modifier =
    pointerInput(Unit) {
        awaitPointerEventScope {
            while (true) {
                awaitPointerEvent(PointerEventPass.Initial).changes.forEach { it.consume() }
            }
        }
    }

/** 拖过整页宽的这么多,放手就回去 */
internal const val BACK_FRACTION = 0.35f

/** 放手时按手的速度往前推这么久再判:快快一甩,没拖过那条线也回去 */
private const val FLING_LOOKAHEAD_SECONDS = 0.15f

/** 拖出去之后这么久还没真的退成,就滑回来 */
private const val BACK_REFUSED_MS = 200L

/** 底下那页退多远(占整页宽) */
private const val BENEATH_SHIFT = 0.22f

/** 底下那页压暗到多深 */
private const val BENEATH_DIM = 0.5f
