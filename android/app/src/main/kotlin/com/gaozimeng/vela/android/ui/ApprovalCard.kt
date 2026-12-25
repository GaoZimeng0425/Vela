package com.gaozimeng.vela.android.ui

import androidx.compose.animation.animateColorAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.approvals.ApprovalEnding
import com.gaozimeng.vela.android.approvals.ApprovalNotice
import com.gaozimeng.vela.android.approvals.ApprovalState
import com.gaozimeng.vela.android.approvals.ENDING_DISPLAY_MS
import com.gaozimeng.vela.android.approvals.approvalRemainingText
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.ApprovalRequest
import com.gaozimeng.vela.android.ui.components.GlassCard
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.components.rememberHaptics
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.velaEffects
import kotlinx.coroutines.delay

/**
 * 放行卡与它的一叠(对话页在输入条上方;别的页从底部升起,见 ui/nav/ApprovalDock.kt;docs/design/approval-card.md 的手机版):
 * - 挂着的卡按挂出先后,最旧的在最上面;有卡才出。同一张玻璃,靠琥珀的「待放行」徽标与一排按钮提醒人。
 * - 卡上:徽标、剩余时间与「⋯」一行,任务说明一行、问的话、命令块(等宽,空 = 不出;超过六行在块里滚),
 *   底下拒绝与放行两粒并排占满;「始终允许」与它的范围说明收在「⋯」里(没有 alwaysScope 就没有「⋯」)。
 * - 一张卡结束时,就在原处换成结局那句话(如「已在 Mac 上放行」),停四秒再撤(展示时长由流管)。
 * - 来一张长出来、走一张收回去,动到一半能接着走([ApprovalSlots])。
 * - 按下的那一瞬到回复回来之前按钮不可再按([answeringIds] 是正在答的编号)。
 * 剩余时间每半分钟走一格;时刻从 [now] 起算,预览给定值、真机用系统钟。
 */

/** 回答之后的提示那句话(空与错:说出了什么) */
fun approvalNoticeText(notice: ApprovalNotice): String =
    when (notice) {
        ApprovalNotice.AlwaysNotOffered -> "这次说不清「始终允许」的范围,请选放行或拒绝"
        ApprovalNotice.AnswerFailed -> "没答上,请再试一次"
    }

@Composable
fun ApprovalStack(
    state: ApprovalState,
    answeringIds: Set<String>,
    onAnswer: (String, ApprovalDecision) -> Unit,
    onDismissNotice: () -> Unit,
    modifier: Modifier = Modifier,
    notice: ApprovalNotice? = null,
    highlightId: String? = null,
    now: Long = System.currentTimeMillis(),
) {
    // 剩余时间的钟:有卡才走,每半分钟一格;第一格之前用传入的时刻(截图预览给定值,不出会变的字)
    var tickMs by remember { mutableLongStateOf(now) }
    LaunchedEffect(state.pending.isEmpty()) {
        // 先对齐传入的时刻再走:卡隔了一阵又出现时,不从上一轮的旧时刻续算
        tickMs = now
        while (state.pending.isNotEmpty()) {
            delay(TICK_MS)
            tickMs = System.currentTimeMillis()
        }
    }
    val slots = rememberApprovalSlots(state)
    NoticeEffects(notice, alone = state.pending.isEmpty(), onDismissNotice)
    if (slots.isEmpty() && notice == null) return

    Column(modifier = modifier.fillMaxWidth()) {
        notice?.let {
            PressTarget(onClick = onDismissNotice, modifier = Modifier.fillMaxWidth()) {
                Text(
                    text = approvalNoticeText(it),
                    style = VelaType.caption,
                    color = VelaColors.textSecondary,
                    modifier = Modifier.fillMaxWidth(),
                )
            }
        }
        slots.forEach { slot ->
            slots.SlotView(slot) { ending ->
                if (ending != null) {
                    ApprovalEndingCard(ending)
                } else {
                    val card = slot.card ?: return@SlotView
                    ApprovalCard(
                        card = card,
                        serverOffsetMs = state.serverOffsetMs,
                        answering = card.requestId in answeringIds,
                        highlighted = card.requestId == highlightId,
                        onAnswer = onAnswer,
                        nowMs = tickMs,
                    )
                }
            }
        }
    }
}

/** 没送到的那句提示:出来时震一下;已经没有卡在等了,它自己停一会儿就收,不留到下一张卡来 */
@Composable
private fun NoticeEffects(
    notice: ApprovalNotice?,
    alone: Boolean,
    onDismiss: () -> Unit,
) {
    val haptics = rememberHaptics()
    LaunchedEffect(notice) {
        if (notice != null) haptics.reject()
    }
    LaunchedEffect(notice, alone) {
        if (notice != null && alone) {
            delay(ENDING_DISPLAY_MS)
            onDismiss()
        }
    }
}

/** 一张在等的放行卡 */
@Composable
fun ApprovalCard(
    card: ApprovalRequest,
    serverOffsetMs: Long,
    answering: Boolean,
    highlighted: Boolean,
    onAnswer: (String, ApprovalDecision) -> Unit,
    modifier: Modifier = Modifier,
    nowMs: Long = System.currentTimeMillis(),
    /** 预览用:「⋯」一出来就点开着 */
    moreInitiallyOpen: Boolean = false,
) {
    var moreOpen by rememberSaveable(card.requestId) { mutableStateOf(moreInitiallyOpen) }
    val fill by animateColorAsState(if (highlighted) VelaColors.fillActive else VelaColors.fill, velaEffects(), label = "cardFill")
    GlassCard(modifier = modifier.fillMaxWidth(), fill = fill) {
        Column(verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
                PendingBadge()
                Text(
                    text = approvalRemainingText(card.deadlineMs, serverOffsetMs, nowMs),
                    style = VelaType.caption,
                    color = VelaColors.textSecondary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                ApprovalMore(request = card, open = moreOpen, onToggle = { moreOpen = !moreOpen })
            }
            // 那件任务的说明一行(通知上也是它);读不出时 Mac 给「读不出」,再空就不出这行
            if (card.taskInstruction.isNotEmpty()) {
                Text(
                    text = card.taskInstruction,
                    style = VelaType.caption,
                    color = VelaColors.textSecondary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            Text(text = card.question, style = VelaType.body, color = VelaColors.primary)
            ApprovalCommand(card.command)
            ApprovalActions(
                request = card,
                moreOpen = moreOpen,
                enabled = !answering,
                onAnswer = { onAnswer(card.requestId, it) },
            )
        }
    }
}

/** 一张已结束、还在展示结局的卡 */
@Composable
fun ApprovalEndingCard(
    ending: ApprovalEnding,
    modifier: Modifier = Modifier,
) {
    GlassCard(modifier = modifier.fillMaxWidth()) {
        Text(
            text = ending.resolved.text,
            style = VelaType.body,
            color = VelaColors.textSecondary,
        )
    }
}

/** 「待放行」徽标:一粒琥珀胶囊(DESIGN.md「徽标」) */
@Composable
private fun PendingBadge() {
    Box(
        Modifier
            .clip(RoundedCornerShape(DesignTokens.Radius.full.dp))
            .background(VelaColors.amberTint)
            .padding(
                horizontal = DesignTokens.Spacing.md.dp,
                vertical = DesignTokens.Spacing.xs.dp,
            ),
    ) {
        Text(text = "待放行", style = VelaType.label, color = VelaColors.amber)
    }
}

/** 剩余时间的钟多久走一格 */
private const val TICK_MS = 30_000L
