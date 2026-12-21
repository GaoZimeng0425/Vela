package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.border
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
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.approvals.ApprovalEnding
import com.gaozimeng.vela.android.approvals.ApprovalNotice
import com.gaozimeng.vela.android.approvals.ApprovalState
import com.gaozimeng.vela.android.approvals.approvalRemainingText
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.ApprovalRequest
import com.gaozimeng.vela.android.ui.components.GlassCard
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import kotlinx.coroutines.delay

/**
 * 放行卡与它的一叠(对话页输入卡片的上方,docs/design/approval-card.md 的手机版):
 * - 挂着的卡按挂出先后,最旧的在最上面;有卡才出。同一张玻璃,靠琥珀的「待放行」徽标与一排按钮提醒人。
 * - 卡上:任务说明一行、问的话、命令块(等宽,空 = 不出)、范围说明(有 alwaysScope 才出)、
 *   一排按钮——拒绝 / 始终允许 / 放行(没有 alwaysScope 时不出中间那个)、剩余时间。
 * - 一张卡结束时,卡上换成结局那句话(如「已在 Mac 上放行」),停四秒再撤(展示时长由流管)。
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
    if (state.pending.isEmpty() && state.endings.isEmpty()) return

    Column(modifier = modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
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
        state.pending.forEach { card ->
            ApprovalCard(
                card = card,
                serverOffsetMs = state.serverOffsetMs,
                answering = card.requestId in answeringIds,
                highlighted = card.requestId == highlightId,
                onAnswer = onAnswer,
                nowMs = tickMs,
            )
        }
        // 结局展示:刚刚结束的那几张(新的在前),停够了由流撤掉
        state.endings.asReversed().forEach { ApprovalEndingCard(it) }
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
) {
    GlassCard(modifier = modifier.fillMaxWidth(), fill = if (highlighted) VelaColors.fillActive else VelaColors.fill) {
        Column(verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
            PendingBadge()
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
            if (card.command.isNotEmpty()) CommandBlock(card.command)
            if (card.hasAlwaysScope()) {
                Text(
                    text = card.alwaysScope,
                    style = VelaType.caption,
                    color = VelaColors.textSecondary,
                )
            }
            Row(horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
                DecisionPill(
                    text = "拒绝",
                    fill = VelaColors.fillHover,
                    tint = VelaColors.primary,
                    enabled = !answering,
                    onClick = { onAnswer(card.requestId, ApprovalDecision.APPROVAL_DECISION_DENY) },
                    modifier = Modifier.weight(1f),
                )
                if (card.hasAlwaysScope()) {
                    DecisionPill(
                        text = "始终允许",
                        fill = VelaColors.amberTint,
                        tint = VelaColors.amber,
                        enabled = !answering,
                        onClick = { onAnswer(card.requestId, ApprovalDecision.APPROVAL_DECISION_ALWAYS) },
                        modifier = Modifier.weight(1f),
                    )
                }
                DecisionPill(
                    text = "放行",
                    fill = VelaColors.greenTint,
                    tint = VelaColors.green,
                    enabled = !answering,
                    onClick = { onAnswer(card.requestId, ApprovalDecision.APPROVAL_DECISION_ALLOW) },
                    modifier = Modifier.weight(1f),
                )
            }
            Text(
                text = approvalRemainingText(card.deadlineMs, serverOffsetMs, nowMs),
                style = VelaType.caption,
                color = VelaColors.textTertiary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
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

/** 命令块:等宽,一层白阶(components.code-block 的方子) */
@Composable
private fun CommandBlock(command: String) {
    Box(
        Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(DesignTokens.Radius.md.dp))
            .background(VelaColors.fillHover)
            .padding(DesignTokens.Spacing.md.dp),
    ) {
        Text(text = command, style = VelaType.mono, color = VelaColors.primary)
    }
}

/** 决定按钮:一粒胶囊(DESIGN.md「胶囊按钮」的放行三色);点不了的字退灰、不响应按下 */
@Composable
private fun DecisionPill(
    text: String,
    fill: Color,
    tint: Color,
    enabled: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    PressTarget(onClick = onClick, modifier = modifier, enabled = enabled) {
        val shape = RoundedCornerShape(DesignTokens.Radius.full.dp)
        Box(
            Modifier
                .clip(shape)
                .background(if (enabled) fill else VelaColors.fill)
                .border(Hairline, VelaColors.glassEdge, shape)
                .padding(
                    horizontal = DesignTokens.Spacing.sm.dp,
                    vertical = DesignTokens.Spacing.sm.dp,
                ),
            contentAlignment = Alignment.Center,
        ) {
            Text(
                text = text,
                style = VelaType.label,
                color = if (enabled) tint else VelaColors.textTertiary,
                maxLines = 1,
            )
        }
    }
}

/** 剩余时间的钟多久走一格 */
private const val TICK_MS = 30_000L
