package com.gaozimeng.vela.android.ui.components

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.detectVerticalDragGestures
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
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Velocity
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.TouchTarget
import com.gaozimeng.vela.android.ui.theme.VelaColors
import kotlin.math.roundToInt

/** 从面板外面拖它(「现在」条往上拖开) */
@Composable
internal fun Modifier.dragSheet(
    state: SheetState,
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
 * 面板自己身上的手势:哪儿都能拖;里面的列表没到顶先滚列表,到了顶手指还在往下就接着拖面板,往回推先把面板推回位。
 * [onOpen] 为 null 的面板收起后叫不回来:收的途中不再接手势。
 */
@Composable
private fun Modifier.sheetGestures(
    state: SheetState,
    open: Boolean,
    onOpen: (() -> Unit)?,
    onClose: () -> Unit,
): Modifier {
    val live by rememberUpdatedState(open || onOpen != null)
    val settle by rememberUpdatedState { velocity: Float ->
        // 按着的时候已经被别处收掉、又叫不回来的:只能接着收,判成「开」会停在一块去不掉的面板上
        if (!open && onOpen == null) {
            state.animateTo(0f)
        } else if (state.release(velocity, open)) {
            onOpen?.invoke()
        } else {
            onClose()
        }
    }
    val connection = remember(state) { SheetScroll(state) }
    return watchFinger(
        onDown = {
            val held = live && state.midway
            if (live) {
                state.touched = true
                if (state.moving) state.hold()
            }
            held
        },
        onUp = { velocity ->
            val touched = state.touched
            state.touched = false
            // 停在到位那一格的不用管;半路上的(拖到一半、按住又松手)照当下的位置走完
            if (touched && (state.offRest || state.moving)) settle(velocity)
        },
    ).nestedScroll(connection)
        // 标题、空白、没有列表的时候:里面没人认这一下才归它
        .pointerInput(state) {
            detectVerticalDragGestures { change, dragged ->
                change.consume()
                if (state.touched) state.drag(dragged)
            }
        }
}

/** 内容滚动与面板之间怎么分这一下 */
private class SheetScroll(
    private val state: SheetState,
) : NestedScrollConnection {
    override fun onPreScroll(
        available: Offset,
        source: NestedScrollSource,
    ): Offset {
        if (!byFinger(source)) return Offset.Zero
        val dy = available.y
        // 面板被拉下去了,手往回推:先推面板。拉过了顶往下回:先收那一点
        val panelFirst = (dy < 0f && state.progress < 1f) || (dy > 0f && state.pulledPast > 0f)
        return if (panelFirst) Offset(0f, state.drag(dy, pastTop = false)) else Offset.Zero
    }

    override fun onPostScroll(
        consumed: Offset,
        available: Offset,
        source: NestedScrollSource,
    ): Offset {
        val down = if (byFinger(source) && available.y > 0f) state.drag(available.y) else 0f
        // 横向滚剩下的不外传:面板可能盖在能右滑返回的页上
        return Offset(available.x, down)
    }

    /** 面板不在位上时,这一甩是甩面板的,列表不跟着飞 */
    override suspend fun onPreFling(available: Velocity): Velocity = if (state.offRest) available else Velocity.Zero

    override suspend fun onPostFling(
        consumed: Velocity,
        available: Velocity,
    ): Velocity = Velocity(available.x, 0f)

    private fun byFinger(source: NestedScrollSource) = state.touched && source == NestedScrollSource.UserInput
}

/**
 * 从底部拉上来的面板的壳:身后压暗、从底部升起、跟手,到位一下轻触感,返回键与点身后收起。
 * 收着时整个不在组合里。[onTop] 为假(被别的页盖着)时返回键不归它。
 */
@Composable
internal fun DragSheet(
    state: SheetState,
    open: Boolean,
    onOpen: (() -> Unit)?,
    onClose: () -> Unit,
    onTop: Boolean,
    heightFraction: Float,
    grabTag: String,
    panelTag: String,
    header: @Composable () -> Unit,
    modifier: Modifier = Modifier,
    content: @Composable ColumnScope.() -> Unit,
) {
    LaunchedEffect(open) {
        val to = if (open) 1f else 0f
        if (state.target != to) state.animateTo(to)
    }
    ArrivalTick(state)
    BackHandler(enabled = open && onTop) { onClose() }

    val visible by remember(state) { derivedStateOf { state.progress > 0f } }
    if (!visible && !open) return
    val stretch = with(LocalDensity.current) { MAX_STRETCH.dp.toPx() }
    Box(
        // 面板上横着拖是选字、滚字,不是把底下整页拖回去
        modifier.fillMaxSize().pointerInput(Unit) { detectHorizontalDragGestures { _, _ -> } },
        contentAlignment = Alignment.BottomCenter,
    ) {
        Backdrop(state, open, onClose)
        BottomPanel(
            modifier =
            Modifier
                .fillMaxHeight(heightFraction)
                .stretchedUp(state) { rubber(state.pulledPast, stretch).roundToInt() }
                .sheetGestures(state, open, onOpen, onClose)
                // 面板自己的地方接住点击,不漏给身后那层
                .pointerInput(Unit) { detectTapGestures {} }
                .testTag(panelTag),
            risen = { state.progress },
        ) {
            Grab(grabTag, header)
            content()
        }
    }
}

/** 到位那一下轻触感:一次打开只响一次,手在顶上来回蹭不连着响 */
@Composable
private fun ArrivalTick(state: SheetState) {
    val haptics = rememberHaptics()
    LaunchedEffect(state) {
        var done = state.progress >= 1f
        snapshotFlow { state.progress }.collect {
            if (it <= 0f) done = false
            if (it >= 1f && !done) {
                done = true
                haptics.tick()
            }
        }
    }
}

/** 身后的暗,跟着面板的位置走;点它收起 */
@Composable
private fun Backdrop(
    state: SheetState,
    open: Boolean,
    onClose: () -> Unit,
) {
    val tapToClose =
        Modifier
            .clickable(
                interactionSource = remember { MutableInteractionSource() },
                indication = null,
                onClickLabel = "收起",
                onClick = onClose,
            )
            .semantics { contentDescription = "收起" }
    Box(
        Modifier
            .fillMaxSize()
            .graphicsLayer { alpha = state.progress * DIM }
            .background(VelaColors.backdrop)
            // 收起的途中只剩一层淡出的暗,不再吃点击
            .then(if (open) tapToClose else Modifier),
    )
}

/** 底边不动、往上多长出 [extra]:到头了还往上拉时面板是拉长,底下不露缝 */
private fun Modifier.stretchedUp(
    state: SheetState,
    extra: () -> Int,
): Modifier =
    layout { measurable, constraints ->
        state.height = constraints.maxHeight
        val more = extra()
        val tall = constraints.maxHeight + more
        val placeable = measurable.measure(constraints.copy(minHeight = tall, maxHeight = tall))
        layout(placeable.width, constraints.maxHeight) { placeable.place(0, -more) }
    }

/** 上沿:一道拖把手与标题 */
@Composable
private fun Grab(
    tag: String,
    header: @Composable () -> Unit,
) {
    Column(
        Modifier
            .fillMaxWidth()
            .heightIn(min = TouchTarget)
            .testTag(tag),
        verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
    ) {
        Box(
            Modifier
                .align(Alignment.CenterHorizontally)
                .size(width = DesignTokens.Spacing.xxl.dp * 2, height = DesignTokens.Spacing.xs.dp)
                .clip(RoundedCornerShape(DesignTokens.Radius.full.dp))
                .background(VelaColors.fillEmphasis),
        )
        header()
    }
}

/** 身后压暗到多深 */
private const val DIM = 0.6f

/** 到头了再拉,最多长出这么多(dp) */
private const val MAX_STRETCH = 24
