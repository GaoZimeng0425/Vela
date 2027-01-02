package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.systemGestureExclusion
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.State
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.chat.FeedItem
import com.gaozimeng.vela.android.ui.components.rememberHaptics
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.RailBandWidth
import com.gaozimeng.vela.android.ui.theme.RailBarThickness
import com.gaozimeng.vela.android.ui.theme.RailReach
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import kotlin.math.floor
import kotlin.math.roundToInt

/** 正按着边滑边看:看到哪一句([at]),按下时那一段从哪一句摆起([from])。记键不记序号:中途列表会长 */
private data class Scrub(
    val at: Any,
    val from: Any,
)

/**
 * 对话页左边缘的用户消息指示条:用户说过的一句话一条短横线,当前读到的那一轮(停在底时是最后一句)那条更长更亮。
 * 点一下跳过去,按住上下滑先看那句话的开头、松手跳(怎么摆见 [railFit],手势见 [railGestures])。
 *
 * [modifier] 给出可视的对话区(顶栏与输入条之间),整列在里面竖向居中;除了那条触摸带,别处不接触摸。
 * 滚动时哪一条是当前靠 [derivedStateOf] 得出,换了一轮才重画,只重画这几条。
 */
@Composable
internal fun MessageRail(
    scroll: FeedScroll,
    feed: List<FeedItem>,
    onJump: (Any) -> Unit,
    modifier: Modifier = Modifier,
) {
    val rail = remember(feed) { railMarks(feed) }
    // 话没变就还是原来那一份:流式写着的时候列表每来一段换一次,短横线不能跟着重组
    val marks = rememberByContent(rail.marks)
    // 归哪一句的表跟着列表换,放在普通的格子里:放进组合里写的 State,读它的几条每次都重组。
    // 算当前那条的 derivedStateOf 靠列表量完的 layoutInfo 重算,那时这里已经是新的
    val latest = remember { Latest(rail) }
    SideEffect { latest.rail = rail }
    if (marks.size < 2) return
    BoxWithConstraints(modifier) {
        val tightest = DesignTokens.Spacing.xs.dp + RailBarThickness
        val fit =
            railFit(
                count = marks.size,
                height = maxHeight.value,
                comfortable = DesignTokens.Spacing.md.toFloat(),
                tightest = tightest.value,
            )
        if (fit != null) Rail(scroll, marks, latest, fit, onJump, available = maxHeight)
    }
}

/** 最新算出来的那一份 */
private class Latest(
    var rail: RailMarks,
)

/** 内容相等就还给原来那一份(remember(键) 对 List 按实例比) */
@Composable
private fun <T : Any> rememberByContent(value: T): T {
    val kept = remember { mutableListOf(value) }
    if (kept[0] != value) kept[0] = value
    return kept[0]
}

@Composable
private fun Rail(
    scroll: FeedScroll,
    marks: List<RailMark>,
    /** 哪一行归哪一句随列表变,话没变时 [marks] 还是原来那一份 */
    latest: Latest,
    fit: RailFit,
    onJump: (Any) -> Unit,
    available: Dp,
) {
    var scrub by remember { mutableStateOf<Scrub?>(null) }
    val reading =
        remember(scroll, marks) {
            // 停在底时亮最后一句(三处界面同一条规则),翻上去了按可视范围顶上那一行算
            derivedStateOf {
                val owners = latest.rail
                val top = if (scroll.atLatest) null else scroll.topKey { owners.owner(it) != null }
                top?.let(owners::owner) ?: marks.lastIndex
            }
        }
    // 按着的时候亮手指指的那一句
    val current =
        remember(reading, marks) {
            derivedStateOf { scrub?.let { held -> marks.indexOfFirst { it.key == held.at } }?.takeIf { it >= 0 } ?: reading.value }
        }
    val start by
        remember(current, marks, fit.shown) {
            derivedStateOf {
                val from = scrub?.let { held -> marks.indexOfFirst { it.key == held.from } } ?: -1
                if (from < 0) {
                    railStart(current.value, marks.size, fit.shown)
                } else {
                    from.coerceIn((current.value - fit.shown + 1).coerceAtLeast(0), current.value)
                        .coerceAtMost((marks.size - fit.shown).coerceAtLeast(0))
                }
            }
        }
    val pitch = fit.pitch.dp
    val top = (available - pitch * fit.shown) / 2
    // 话少时整列只有几十 dp 高,手指落不准:上下各多接一截
    val reach = RailReach.coerceAtMost(top)

    Box(
        Modifier
            .padding(top = top - reach)
            .width(RailBandWidth)
            // 贴着屏幕边:不让系统的「从边上滑进来返回」把手指抢走
            .systemGestureExclusion()
            .scrubbing(marks, { start }, pitch, reach, { scrub = it }, onJump)
            .padding(vertical = reach),
    ) {
        Column(Modifier.testTag("message-rail")) {
            for (position in 0 until fit.shown) {
                val index = start + position
                val mark = marks.getOrNull(index) ?: break
                key(mark.key) {
                    RailBar(
                        label = mark.label,
                        index = index,
                        current = current,
                        fade = railFade(position, start, fit.shown, marks.size),
                        pitch = pitch,
                        onJump = { onJump(mark.key) },
                    )
                }
            }
        }
    }
    scrub?.let { held ->
        marks.getOrNull(current.value)?.takeIf { it.key == held.at }?.let { mark ->
            RailPeek(mark.label, centerY = top + pitch * (current.value - start) + pitch / 2)
        }
    }
}

/** 触摸带的手势接到指示条上:手指的高度换成第几句,换一句轻震一下 */
@Composable
private fun Modifier.scrubbing(
    marks: List<RailMark>,
    start: () -> Int,
    pitch: Dp,
    /** 第一条上面、最后一条下面多接的那一截 */
    reach: Dp,
    onScrub: (Scrub?) -> Unit,
    onJump: (Any) -> Unit,
): Modifier {
    val haptics = rememberHaptics()
    val latestMarks by rememberUpdatedState(marks)
    val latestStart by rememberUpdatedState(start)
    val latestPitch by rememberUpdatedState(pitch)
    val latestReach by rememberUpdatedState(reach)
    val latestOnScrub by rememberUpdatedState(onScrub)
    val latestOnJump by rememberUpdatedState(onJump)
    return pointerInput(Unit) {
        // [from] 起往下第几条:滑出带外接着往前、往后数
        fun markAt(
            y: Float,
            from: Int,
        ): Any = latestMarks[(from + floor((y - latestReach.toPx()) / latestPitch.toPx()).toInt()).coerceIn(0, latestMarks.lastIndex)].key
        var held: Scrub? = null
        railGestures(
            // 点在多接的那一截里算最靠边的那一条
            onTap = { y ->
                val edge = latestReach.toPx()
                latestOnJump(markAt(y.coerceIn(edge, (size.height - edge - 1).coerceAtLeast(edge)), latestStart()))
            },
            onScrub = { y ->
                val from = held?.from ?: latestMarks[latestStart()].key
                val at = markAt(y, latestMarks.indexOfFirst { it.key == from }.coerceAtLeast(0))
                if (held?.at != at) haptics.tick()
                held = Scrub(at, from)
                latestOnScrub(held)
            },
            // 用手上记的:抬手可能赶在重组之前
            onRelease = { held?.let { latestOnJump(it.at) } },
            onEnd = {
                held = null
                latestOnScrub(null)
            },
        )
    }
}

/** 一条短横线,占 [pitch] 高。触摸归整条带管;读屏与键盘一条条到得了 */
@Composable
private fun RailBar(
    label: String,
    index: Int,
    current: State<Int>,
    fade: Float,
    pitch: Dp,
    onJump: () -> Unit,
) {
    val reading by remember(current, index) { derivedStateOf { current.value == index } }
    var focused by remember { mutableStateOf(false) }
    val lit = reading || focused
    Box(
        Modifier
            .fillMaxWidth()
            .height(pitch)
            .semantics {
                contentDescription = "跳到:$label"
                role = Role.Button
                selected = reading
                onClick {
                    onJump()
                    true
                }
            }.onKeyEvent {
                val press = it.key == Key.Enter || it.key == Key.DirectionCenter || it.key == Key.NumPadEnter
                if (press && it.type == KeyEventType.KeyUp) onJump()
                press
            }.onFocusChanged { focused = it.isFocused }
            .focusable(),
        contentAlignment = Alignment.CenterStart,
    ) {
        Box(
            Modifier
                .padding(start = DesignTokens.Spacing.xs.dp)
                .size(width = if (lit) DesignTokens.Spacing.md.dp else DesignTokens.Spacing.sm.dp, height = RailBarThickness)
                .graphicsLayer { alpha = fade }
                .background(if (lit) VelaColors.primary else VelaColors.textTertiary, RoundedCornerShape(DesignTokens.Radius.full.dp)),
        )
    }
}

/** 按住时手指旁边浮出的那句话开头,一行,中心对着 [centerY];贴着可视区不出界。身后有字,底是实的 */
@Composable
private fun RailPeek(
    label: String,
    centerY: Dp,
) {
    val shape = RoundedCornerShape(DesignTokens.Radius.md.dp)
    Text(
        text = label,
        style = VelaType.body,
        color = VelaColors.primary,
        maxLines = 1,
        overflow = TextOverflow.Ellipsis,
        modifier =
        Modifier
            .layout { measurable, constraints ->
                val left = RailBandWidth.roundToPx()
                val room = (constraints.maxWidth - left - DesignTokens.Spacing.lg.dp.roundToPx()).coerceAtLeast(0)
                val bubble = measurable.measure(constraints.copy(minWidth = 0, minHeight = 0, maxWidth = room))
                val y = (centerY.toPx() - bubble.height / 2f).roundToInt()
                layout(constraints.maxWidth, constraints.maxHeight) {
                    bubble.place(left, y.coerceIn(0, (constraints.maxHeight - bubble.height).coerceAtLeast(0)))
                }
            }.clip(shape)
            .background(VelaColors.backdrop)
            .background(VelaColors.fillActive)
            .border(Hairline, VelaColors.glassEdge, shape)
            .padding(horizontal = DesignTokens.Spacing.md.dp, vertical = DesignTokens.Spacing.sm.dp)
            .testTag("rail-peek"),
    )
}
