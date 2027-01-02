package com.gaozimeng.vela.android.ui

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateContentSize
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.rememberScrollableState
import androidx.compose.foundation.gestures.scrollable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.shape.GenericShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.Placeable
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.util.lerp
import com.gaozimeng.vela.android.ui.components.LocalFrost
import com.gaozimeng.vela.android.ui.components.frosted
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.HighlightInset
import com.gaozimeng.vela.android.ui.theme.TouchTarget
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.velaEffects
import com.gaozimeng.vela.android.ui.theme.velaSpatial
import com.gaozimeng.vela.android.ui.theme.velaSpatialFast
import kotlin.math.max

/** 收起时的输入条多高:一粒药丸,一行触控区加上下各一档 xs(48 + 4 × 2 = 56)。参照上量到的就是 56 */
internal val ComposerCollapsedHeight: Dp = TouchTarget + DesignTokens.Spacing.xs.dp * 2

/** 看得见的圆与胶囊离输入条左、右、下(收起时还有上)多远:上下是 (56 − 36) / 2,左右照它 */
internal val ComposerVisibleEdge: Dp = (ComposerCollapsedHeight - ComposerButtonSize) / 2

/**
 * 展开时的输入条多高:收起的高度再加一行输入框(那一行也按触控区算高)。
 * 参照上量到 102,这里 104:四周留白只能取 4dp 一档,多出来的 2dp 看不出来,不为它往刻度里加新的一档
 */
internal val ComposerExpandedHeight: Dp = ComposerCollapsedHeight + TouchTarget

/**
 * 输入条的圆角,收起展开都一样:里面按钮离外框 [ComposerVisibleEdge]、半径是自己高度的一半,
 * 外框取两者之和就同心(10 + 18 = 28,正好是药丸高度的一半)
 */
internal val ComposerCornerRadius: Dp = ComposerCollapsedHeight / 2

/**
 * 输入条的外壳与里面几样东西的摆法:最左边「+」([plus]),挨着它是档位胶囊([chip]),右边几粒按钮([actions]),
 * 输入框([field]),有附件时最上面一排附件块([tray])。
 *
 * 收起时一行,输入框夹在中间;展开时([tall])输入框独占上面一层。两种样子之间只有一个 0 到 1 的进度在走,
 * 高度、输入框的位置与宽度都从它算;弹簧可以半路折返,从当下的位置接着走。「+」、胶囊与按钮始终贴着底,展开时原地不动。
 *
 * 边距量的是看得见的圆与胶囊([ComposerVisibleEdge]),不是外面那圈透明的触控区:触控区离边 xs,圆在里面再让 6。
 *
 * 窄屏、大字体时先保住右边的按钮与「+」。胶囊先给占位字([hintWidth],px)让地方,让到两个字为止;
 * 还放不下就是占位字整句不出([ComposerField])。
 *
 * 底是实的(页面底色上叠一层白阶):身后滚着消息,透上来会和「说点什么…」叠在一起。
 */
@Composable
internal fun ComposerSurface(
    tall: Boolean,
    hintWidth: Int,
    plus: @Composable () -> Unit,
    chip: @Composable () -> Unit,
    actions: @Composable () -> Unit,
    field: @Composable () -> Unit,
    /** 附件块;给它的高度不到 [trayHeight] 时它自己画成一行矮的 */
    tray: @Composable () -> Unit,
    /** 没压过的附件块大约多高(没有附件是 0):决定用哪一种时不必两种都组合出来 */
    trayHeight: Dp,
    /** 草稿与附件;一变就从拖开的地方回到底下,看得见正在打的那一行 */
    edited: Any,
    modifier: Modifier = Modifier,
) {
    val kept = LocalApprovalRoomKept.current
    // 压到最矮还放不下时,附件与文字那一块在里面滚:[pulled] 是往下拖出来多少,[hidden] 是量出来顶上藏了多少
    var pulled by remember { mutableFloatStateOf(0f) }
    val hidden = remember { intArrayOf(0) }
    LaunchedEffect(edited) { pulled = 0f }
    val drag =
        rememberScrollableState { delta ->
            val next = (pulled + delta).coerceIn(0f, hidden[0].toFloat())
            (next - pulled).also { pulled = next }
        }
    val expansion = animateFloatAsState(if (tall) 1f else 0f, velaSpatial(), label = "expansion")
    // 胶囊让到最窄也得认得出是哪一档:两个字加省略号
    val measurer = rememberTextMeasurer()
    val shortest = remember(measurer) { measurer.measure(CHIP_SHORTEST, VelaType.label).size.width }
    Box(
        modifier
            .barSurface(RoundedCornerShape(ComposerCornerRadius))
            .testTag("composer-surface")
            .scrollable(drag, Orientation.Vertical)
            // 高度一步到位地量、连着变地画:换行、收起几行字也走同一条弹簧。贴着底长,按钮那一行不动
            .animateContentSize(velaSpatial(), alignment = Alignment.BottomStart),
    ) {
        Layout(contents = listOf(plus, chip, actions, field, tray)) { (pluses, chips, buttons, fields, trays), constraints ->
            val progress = expansion.value.coerceIn(0f, 1f)
            val edge = DesignTokens.Spacing.xs.dp.roundToPx()
            val gap = DesignTokens.Spacing.sm.dp.roundToPx()
            val inset = DesignTokens.Spacing.md.dp.roundToPx()
            val trayEdge = ComposerVisibleEdge.roundToPx()
            val row = TouchTarget.roundToPx()
            val width = constraints.maxWidth

            // 按钮与「+」先拿够自己的,胶囊用占位字剩下的
            val buttonRow = buttons.first().measure(Constraints(maxWidth = width - edge * 2, minHeight = row, maxHeight = row))
            val plusBox = pluses.first().measure(Constraints(maxWidth = row, minHeight = row, maxHeight = row))
            val chipStart = edge + plusBox.width + edge
            val room = width - chipStart - edge - buttonRow.width - gap
            val chipRoom = room - lerp(hintWidth, 0, progress)
            val chipFloor = minOf(shortest + inset * 2, room).coerceAtLeast(row)
            val chipBox = chips.first().measure(Constraints(maxWidth = chipRoom.coerceAtLeast(chipFloor), minHeight = row, maxHeight = row))
            // 能用多高:给放行卡留的那一块扣掉。按钮那一行、一行输入框加附件块放不下时,附件块换矮的
            val spared = if (trayHeight > 0.dp) kept?.px ?: 0 else 0
            val most = if (constraints.hasBoundedHeight) (constraints.maxHeight - spared).coerceAtLeast(0) else Constraints.Infinity
            val fixed = edge * 2 + row * 2
            val compact = fixed + trayEdge + trayHeight.roundToPx() > most
            kept?.squeezed = compact && trayHeight > 0.dp
            val top = if (compact) edge else trayEdge
            // 附件块看给它的高度决定画哪一种
            val trayRoom = if (compact) ComposerButtonSize.roundToPx() else Constraints.Infinity
            val trayBounds = Constraints(maxWidth = (width - trayEdge * 2).coerceAtLeast(0), maxHeight = trayRoom)
            val files = trays.firstOrNull()?.measure(trayBounds)
            val filesHeight = files?.let { top + it.height } ?: 0

            val start = lerp(chipStart + chipBox.width + gap, inset, progress)
            val end = lerp(edge + buttonRow.width, inset, progress)
            // 展开时抬过整行按钮(连它底下那一档):几行字的时候也不压着按钮的触控区
            val lift = lerp(edge, edge + row, progress)
            val tallest =
                if (constraints.hasBoundedHeight) (most - edge * 2 - row - filesHeight).coerceAtLeast(row) else Constraints.Infinity
            val fieldBox = fields.first().measure(Constraints.fixedWidth((width - start - end).coerceAtLeast(0)).copy(maxHeight = tallest))

            val body =
                if (tall) {
                    max(ComposerExpandedHeight.roundToPx(), fieldBox.height + edge * 2 + row)
                } else {
                    max(ComposerCollapsedHeight.roundToPx(), fieldBox.height + edge * 2)
                }
            val wanted = body + filesHeight
            val height = minOf(wanted, constraints.maxHeight)
            // 按钮那一行钉在底下,永远整个露着;放不下的部分藏在顶上,拖下来看
            hidden[0] = if (files != null) (wanted - height).coerceAtLeast(0) else 0
            val shift = minOf(pulled.toInt(), hidden[0])
            val rowTop = height - edge - row
            layout(width, height) {
                files?.let { placeAbove(it, trayEdge, top - hidden[0] + shift, rowTop.takeIf { hidden[0] > 0 }) }
                plusBox.place(edge, rowTop)
                chipBox.place(chipStart, rowTop)
                buttonRow.place(width - edge - buttonRow.width, rowTop)
                placeAbove(fieldBox, start, height - lift - fieldBox.height + shift, rowTop.takeIf { hidden[0] > 0 })
            }
        }
    }
}

/** 摆在 ([x], [y]);给了 [floor] 时,伸到它下面的部分裁掉(不压到按钮那一行上) */
private fun Placeable.PlacementScope.placeAbove(
    placeable: Placeable,
    x: Int,
    y: Int,
    floor: Int?,
) {
    if (floor == null) return placeable.place(x, y)
    placeable.placeWithLayer(x, y) {
        clip = true
        shape = GenericShape { size, _ -> addRect(Rect(0f, 0f, size.width, (floor - y).toFloat().coerceAtLeast(0f))) }
    }
}

/** 量胶囊最窄多宽用的样子 */
private const val CHIP_SHORTEST = "权限…"

/** 底部那一条(输入条、断开时顶替它的那一条)离屏幕两边、离键盘各留多少;上面叠着放行卡时隔开一档 */
internal val BottomBarMargins =
    PaddingValues(
        start = DesignTokens.Spacing.lg.dp,
        end = DesignTokens.Spacing.lg.dp,
        top = DesignTokens.Spacing.sm.dp,
        bottom = DesignTokens.Spacing.lg.dp,
    )

/** 底部那一条的外壳:毛玻璃(身后没有内容可糊时实底)、描边、顶上受光;落在它上面的手指不漏给身后的消息 */
@Composable
internal fun Modifier.barSurface(shape: Shape): Modifier =
    clip(shape)
        .then(
            if (LocalFrost.current == null) {
                Modifier.background(VelaColors.backdrop).background(VelaColors.fill)
            } else {
                Modifier.frosted()
            },
        )
        .pointerInput(Unit) {}
        .border(Hairline, VelaColors.glassEdge, shape)
        .drawBehind {
            // 卡顶受光那一条(GlassCard 同一张方子)
            val inset = HighlightInset.toPx()
            drawLine(
                color = VelaColors.glassHighlight,
                start = Offset(inset, Hairline.toPx() / 2),
                end = Offset(size.width - inset, Hairline.toPx() / 2),
                strokeWidth = Hairline.toPx(),
            )
        }

/**
 * 从输入条往上长出来的小卡(命令弹窗、换挡的小卡)的开合:从 [origin] 那一角长出来、缩回去,半路能折返。
 * 外面用 [floatAbove] 摆在输入条正上方。
 */
@Composable
internal fun PopFromBar(
    visible: Boolean,
    origin: TransformOrigin,
    modifier: Modifier = Modifier,
    content: @Composable () -> Unit,
) {
    AnimatedVisibility(
        visible = visible,
        enter = fadeIn(velaEffects()) + scaleIn(velaSpatial(), initialScale = POP_SCALE, transformOrigin = origin),
        exit = fadeOut(velaEffects()) + scaleOut(velaSpatialFast(), targetScale = POP_SCALE, transformOrigin = origin),
        modifier = modifier,
    ) { content() }
}

/** 小卡刚冒出来与快收走时多大 */
private const val POP_SCALE = 0.85f

/**
 * 摆在自己本来位置的正上方,不占高度:小卡开合时输入条、放行卡与身后的消息都不挪位。
 * 能用的高度照外面给的,放不下就在小卡里滚。
 */
internal fun Modifier.floatAbove(): Modifier =
    layout { measurable, constraints ->
        val card = measurable.measure(constraints.copy(minWidth = 0, minHeight = 0))
        layout(card.width, 0) { card.place(0, -card.height) }
    }
