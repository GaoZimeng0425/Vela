package com.gaozimeng.vela.android.ui.now

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.proto.ApprovalRequest
import com.gaozimeng.vela.android.proto.TaskCard
import com.gaozimeng.vela.android.tasks.NowLine
import com.gaozimeng.vela.android.tasks.NowTone
import com.gaozimeng.vela.android.tasks.isFinished
import com.gaozimeng.vela.android.tasks.justFinished
import com.gaozimeng.vela.android.tasks.nowLine
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.components.frosted
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.StatusDotSize
import com.gaozimeng.vela.android.ui.theme.TouchTarget
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.velaEffects
import com.gaozimeng.vela.android.ui.theme.velaSpatial
import kotlinx.coroutines.delay

/**
 * 条上此刻该写的那一行。刚做完的那件多留 [FINISHED_HOLD_MS]:只认这里亲眼看着从没结束变成结束的,
 * 打开时本来就结束着的不算。
 */
@Composable
internal fun rememberNowLine(
    cards: List<TaskCard>,
    pending: List<ApprovalRequest>,
    offline: Boolean,
    answered: Set<String> = emptySet(),
): NowLine? {
    // 刚做完的那件与卡在同一次计算里给出:晚一帧的话,条会先闪一下收起或别的任务
    val watched = remember { Watched() }
    val held = remember(cards) { watched.observe(cards) }
    var expired by remember { mutableStateOf<TaskCard?>(null) }
    LaunchedEffect(held) {
        if (held == null) return@LaunchedEffect
        delay(FINISHED_HOLD_MS)
        expired = held
    }
    val finished = held?.takeIf { it !== expired }

    // 几件一起在做时盯住一件,走一步就换的话条会来回跳;盯满 [FOCUS_HOLD_MS] 才轮到别的
    var focus by remember { mutableStateOf<String?>(null) }
    val line =
        remember(cards, pending, offline, finished, focus, answered) {
            nowLine(cards, pending, offline, finished, focus, answered)
        }
    val onScreen = line?.takeIf { it.tone == NowTone.Working || it.tone == NowTone.Stalled }?.taskId
    // 到点放开后哪怕还是同一件,也要重新盯上、重新计时
    LaunchedEffect(onScreen, focus) { if (onScreen != null) focus = onScreen }
    LaunchedEffect(focus) {
        if (focus == null) return@LaunchedEffect
        // 条上换行最多晚一拍([STEP_HOLD_MS]):多留这一拍,看得见的两次换件才隔得够 [FOCUS_HOLD_MS]
        delay(FOCUS_HOLD_MS + STEP_HOLD_MS)
        focus = null
    }
    return line
}

/** 记着哪几件还没结束,好认出「刚做完」 */
private class Watched {
    private var unfinished: Set<String> = emptySet()
    private var held: TaskCard? = null

    fun observe(cards: List<TaskCard>): TaskCard? {
        val resumed = held?.let { kept -> cards.none { it.taskId == kept.taskId && it.column.isFinished() } } == true
        if (resumed) held = null
        justFinished(unfinished, cards)?.let { held = it }
        unfinished = cards.filterNot { it.column.isFinished() }.mapTo(HashSet()) { it.taskId }
        return held
    }
}

/**
 * 同一类状态下换行(换步、换任务)最快 [STEP_HOLD_MS] 一次,期间来的只留最新的;
 * 变成等你、做完、出错,或收起,立刻换。
 */
@Composable
private fun rememberPaced(line: NowLine?): NowLine? {
    var shown by remember { mutableStateOf(line) }
    var cooling by remember { mutableStateOf(false) }
    LaunchedEffect(line, cooling) {
        val urgent = line == null || (line.tone != shown?.tone && line.tone in URGENT_TONES)
        if (line != shown && (urgent || !cooling)) shown = line
    }
    LaunchedEffect(shown) {
        cooling = true
        delay(STEP_HOLD_MS)
        cooling = false
    }
    return shown
}

/**
 * 输入框上方常驻的那一行:正在做哪件、当前这一步,右边是几件在做或「等你 N」。[line] 为 null 就收起、不占地方。
 * 换步时旧字往上走、新字从下面来。[modifier] 里接拖的手势。
 */
@Composable
internal fun NowBar(
    line: NowLine?,
    onOpen: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val shown = rememberPaced(line)
    // 收起的途中状态里已经空了:留着最后那一行走完
    val last = remember { LastLine() }
    if (shown != null) last.line = shown
    AnimatedVisibility(
        visible = shown != null,
        enter = expandVertically(velaSpatial()) + fadeIn(velaEffects()),
        exit = shrinkVertically(velaSpatial()) + fadeOut(velaEffects()),
    ) {
        val content = last.line ?: return@AnimatedVisibility
        val shape = RoundedCornerShape(DesignTokens.Radius.full.dp)
        PressTarget(
            onClick = onOpen,
            onClickLabel = "展开「现在」",
            modifier =
            modifier
                .fillMaxWidth()
                .padding(horizontal = DesignTokens.Spacing.lg.dp)
                // 与上面的放行卡隔开一点
                .padding(top = DesignTokens.Spacing.xs.dp)
                .testTag("now-bar"),
        ) {
            AnimatedContent(
                targetState = content,
                transitionSpec = {
                    (slideInVertically(velaSpatial()) { it } + fadeIn(velaEffects())) togetherWith
                        (slideOutVertically(velaSpatial()) { -it } + fadeOut(velaEffects()))
                },
                contentKey = { Triple(it.taskId, it.detail, it.tone) },
                modifier =
                Modifier
                    .fillMaxWidth()
                    .clip(shape)
                    .frosted()
                    .background(VelaColors.fill)
                    .border(Hairline, VelaColors.glassEdge, shape),
                label = "nowLine",
            ) { NowRow(it) }
        }
    }
}

@Composable
private fun NowRow(line: NowLine) {
    Row(
        Modifier
            .fillMaxWidth()
            .heightIn(min = TouchTarget)
            .padding(horizontal = DesignTokens.Spacing.lg.dp, vertical = DesignTokens.Spacing.sm.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
    ) {
        Box(Modifier.size(StatusDotSize).background(nowDotColor(line.tone), CircleShape))
        Text(
            text = line.title,
            style = VelaType.label,
            color = VelaColors.primary,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.widthIn(max = TitleMaxWidth),
        )
        Text(
            text = line.detail,
            style = VelaType.caption,
            color = VelaColors.textSecondary,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f),
        )
        if (line.badge.isNotEmpty()) NowBadge(line)
    }
}

@Composable
private fun NowBadge(line: NowLine) {
    val waiting = line.tone == NowTone.Waiting
    Text(
        text = line.badge,
        style = VelaType.label,
        color = if (waiting) VelaColors.amber else VelaColors.textSecondary,
        maxLines = 1,
        modifier =
        Modifier
            .clip(RoundedCornerShape(DesignTokens.Radius.full.dp))
            .background(if (waiting) VelaColors.amberTint else VelaColors.fillHover)
            .padding(horizontal = DesignTokens.Spacing.sm.dp, vertical = DesignTokens.Spacing.xs.dp),
    )
}

/** 点的颜色:琥珀只留给「等你」;在做用任务卡「进行中」那一档的蓝 */
internal fun nowDotColor(tone: NowTone): Color =
    when (tone) {
        NowTone.Working -> VelaColors.blue
        NowTone.Waiting -> VelaColors.amber
        NowTone.Stalled -> VelaColors.textTertiary
        NowTone.Done -> VelaColors.green
        NowTone.Failed -> VelaColors.red
    }

private class LastLine {
    var line: NowLine? = null
}

/** 换步最快这么久一次 */
private const val STEP_HOLD_MS = 1_000L

/** 盯着一件至少这么久,才因为别的那件走了一步换过去 */
private const val FOCUS_HOLD_MS = 5_000L

private val URGENT_TONES = setOf(NowTone.Waiting, NowTone.Done, NowTone.Failed)

/** 做完那句停这么久再收 */
private const val FINISHED_HOLD_MS = 3_000L

/** 任务名最宽占这么多,余下的留给这一步:布局约束,不进令牌 */
private val TitleMaxWidth = 120.dp
