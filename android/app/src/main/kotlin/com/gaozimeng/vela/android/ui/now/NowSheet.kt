package com.gaozimeng.vela.android.ui.now

import androidx.activity.compose.BackHandler
import androidx.compose.animation.core.animate
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.draggable
import androidx.compose.foundation.gestures.rememberDraggableState
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.components.BottomPanel
import com.gaozimeng.vela.android.ui.components.rememberHaptics
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.PROGRESS_THRESHOLD
import com.gaozimeng.vela.android.ui.theme.TouchTarget
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.velaSpatialSlow
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.launch

/**
 * 从底部拉上来的「现在」面板的位置:跟着手走,放手顺着手的速度走完,走到一半按住就停在当下。
 * [progress] 0 = 整块在屏幕底下,1 = 到位。
 */
@Stable
internal class NowSheetState(
    private val scope: CoroutineScope,
    open: Boolean,
) {
    var progress by mutableFloatStateOf(if (open) 1f else 0f)
        private set

    /** 正往哪儿走 */
    var target = progress
        private set

    var moving by mutableStateOf(false)
        private set

    /** 面板的高(px),由盖着的那一页量;收着时面板不在组合里,不能等它自己量 */
    var height = 0

    private var velocity = 0f
    private var run: Job? = null

    /** 手指按住了:停在当下 */
    fun hold() {
        run?.cancel()
        velocity = 0f
    }

    /** 跟着手走:往下拖是正的 */
    fun drag(pixelsDown: Float) {
        if (height > 0) progress = (progress - pixelsDown / height).coerceIn(0f, 1f)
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
internal fun rememberNowSheetState(open: Boolean): NowSheetState {
    val scope = rememberCoroutineScope()
    return remember { NowSheetState(scope, open) }
}

/** 拖面板(条上往上拖、面板上沿往下拖)的手势 */
@Composable
internal fun Modifier.dragSheet(
    state: NowSheetState,
    open: Boolean,
    onOpen: () -> Unit,
    onClose: () -> Unit,
): Modifier {
    val isOpen by rememberUpdatedState(open)
    val focus = LocalFocusManager.current
    return draggable(
        state = rememberDraggableState { state.drag(it) },
        orientation = Orientation.Vertical,
        startDragImmediately = state.moving,
        onDragStarted = {
            // 键盘开着时面板会被它顶住:开始拖就收掉
            focus.clearFocus()
            state.hold()
        },
        onDragStopped = { velocity ->
            if (state.release(velocity, isOpen)) onOpen() else onClose()
        },
    )
}

/**
 * 「现在」面板的壳:身后压暗、从底部升起、上沿能拖,到位一下轻触感,返回键与点身后收起。
 * 收着时整个不在组合里。[onTop] 为假(被别的页盖着)时返回键不归它。
 */
@Composable
internal fun NowSheet(
    state: NowSheetState,
    open: Boolean,
    onOpen: () -> Unit,
    onClose: () -> Unit,
    onTop: Boolean,
    modifier: Modifier = Modifier,
    content: @Composable ColumnScope.() -> Unit,
) {
    LaunchedEffect(open) {
        val to = if (open) 1f else 0f
        if (state.target != to) state.animateTo(to)
    }
    val haptics = rememberHaptics()
    LaunchedEffect(state) {
        snapshotFlow { state.progress >= 1f }
            .distinctUntilChanged()
            .drop(1)
            .collect { arrived -> if (arrived) haptics.tick() }
    }
    BackHandler(enabled = open && onTop) { onClose() }

    val visible by remember(state) { derivedStateOf { state.progress > 0f } }
    if (!visible && !open) return
    val tapToClose =
        Modifier
            .clickable(
                interactionSource = remember { MutableInteractionSource() },
                indication = null,
                onClickLabel = "收起",
                onClick = onClose,
            )
            .semantics { contentDescription = "收起" }
    Box(modifier.fillMaxSize(), contentAlignment = Alignment.BottomCenter) {
        Box(
            Modifier
                .fillMaxSize()
                .graphicsLayer { alpha = state.progress * DIM }
                .background(VelaColors.backdrop)
                // 收起的途中只剩一层淡出的暗,不再吃点击
                .then(if (open) tapToClose else Modifier),
        )
        BottomPanel(
            modifier =
            Modifier
                .fillMaxHeight(HEIGHT_FRACTION)
                // 面板自己的地方接住点击,不漏给身后那层
                .pointerInput(Unit) { detectTapGestures {} }
                .testTag("now-panel"),
            risen = { state.progress },
        ) {
            Grab(Modifier.dragSheet(state, open, onOpen, onClose).testTag("now-grab"))
            content()
        }
    }
}

/** 上沿:一道拖把手与标题,整块都能拖 */
@Composable
private fun Grab(modifier: Modifier = Modifier) {
    Column(
        modifier
            .fillMaxWidth()
            .heightIn(min = TouchTarget),
        verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
    ) {
        Box(
            Modifier
                .align(Alignment.CenterHorizontally)
                .size(width = DesignTokens.Spacing.xxl.dp * 2, height = DesignTokens.Spacing.xs.dp)
                .clip(RoundedCornerShape(DesignTokens.Radius.full.dp))
                .background(VelaColors.fillEmphasis),
        )
        Text(text = "现在", style = VelaType.title, color = VelaColors.primary)
    }
}

/** 面板最高占屏幕这么多:上面露得出原来那一页 */
internal const val HEIGHT_FRACTION = 0.85f

/** 身后压暗到多深 */
private const val DIM = 0.6f

/** 从收着拖起,过了这么多就开 */
private const val OPEN_FRACTION = 0.25f

/** 开着往下拖,掉到这以下就收 */
private const val KEEP_OPEN_FRACTION = 0.65f

private const val FLING_LOOKAHEAD_SECONDS = 0.15f
