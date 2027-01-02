package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.approvals.approvalRemainingText
import com.gaozimeng.vela.android.approvals.withVisibleMarks
import com.gaozimeng.vela.android.proto.Question
import com.gaozimeng.vela.android.questions.QuestionActions
import com.gaozimeng.vela.android.questions.QuestionDraft
import com.gaozimeng.vela.android.questions.QuestionView
import com.gaozimeng.vela.android.ui.components.CapsuleButton
import com.gaozimeng.vela.android.ui.components.GlassCard
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import kotlinx.coroutines.delay

/**
 * 问卡(ADR-0070 第 11 条,样子照放行卡、内容照 Mac 的问卡):徽标、小标题与剩余时间一行,问的话、说明、
 * 选项行、自己写的一行,底下「跳过」(多选时加「提交」)。出的位置与放行卡同一处,有放行在等时先出放行。
 * 一张结束时原处换成 Mac 给的那句结局。只有这张卡上的东西算回答。
 */
@Composable
internal fun QuestionStack(
    view: QuestionView,
    actions: QuestionActions,
    modifier: Modifier = Modifier,
    highlightId: String? = null,
    now: Long = System.currentTimeMillis(),
) {
    if (view.isEmpty) return
    Column(modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
        view.state.ending?.let { ending ->
            GlassCard(Modifier.fillMaxWidth()) {
                Text(ending.resolved.text, style = VelaType.body, color = VelaColors.textSecondary)
            }
        }
        val card = view.state.pending ?: return@Column
        val draft = view.draft ?: return@Column
        // 换了一张就从头来:紧接着顶上来的那张,防误点的那一小会儿要重新算
        key(card.requestId) {
            QuestionCard(
                card = card,
                draft = draft,
                remaining = rememberRemaining(card, view.state.serverOffsetMs, now),
                sending = view.sending,
                failed = view.failed,
                highlighted = card.requestId == highlightId,
                actions = actions,
            )
        }
    }
}

/** 剩余时间那句,每半分钟走一格(同放行卡) */
@Composable
private fun rememberRemaining(
    card: Question,
    serverOffsetMs: Long,
    now: Long,
): String {
    var tickMs by remember { mutableLongStateOf(now) }
    LaunchedEffect(card.requestId) {
        tickMs = now
        while (true) {
            delay(TICK_MS)
            tickMs = System.currentTimeMillis()
        }
    }
    return approvalRemainingText(card.deadlineMs, serverOffsetMs, tickMs)
}

@Composable
private fun QuestionCard(
    card: Question,
    draft: QuestionDraft,
    remaining: String,
    sending: Boolean,
    failed: Boolean,
    highlighted: Boolean,
    actions: QuestionActions,
) {
    // 刚出来、刚挪了位的那一小会儿点了不算:单选点一下就交
    val gate = rememberAnswerGate()
    val counted: (() -> Unit) -> Unit = { act -> if (gate.counts) act() }
    GlassCard(
        modifier = Modifier.fillMaxWidth(),
        fill = if (highlighted) VelaColors.fillActive else VelaColors.fill,
    ) {
        Column(verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
            QuestionHead(card, remaining)
            Text(card.question.withVisibleMarks(), style = VelaType.body, color = VelaColors.primary)
            if (card.detail.isNotEmpty()) {
                Text(card.detail.withVisibleMarks(), style = VelaType.caption, color = VelaColors.textSecondary)
            }
            Column(Modifier.answerGate(gate), verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
                card.optionsList.forEachIndexed { index, option ->
                    QuestionOptionRow(
                        option = option,
                        multiple = card.multiple,
                        picked = index in draft.picked,
                        recommended = card.hasRecommended() && card.recommended == index,
                        enabled = !sending,
                        onClick = { counted { actions.pick(card.requestId, index) } },
                    )
                }
                QuestionInput(
                    field = draft.custom,
                    placeholder = if (card.optionsCount == 0) "写你的回答" else "其他…自己写一个",
                    multiple = card.multiple,
                    enabled = !sending,
                    onSend = { actions.submit(card.requestId) },
                )
                if (failed) Text("没答上,请再试一次", style = VelaType.caption, color = VelaColors.amber)
                QuestionButtons(
                    multiple = card.multiple,
                    canSubmit = draft.picked.isNotEmpty() || draft.custom.text.isNotBlank(),
                    enabled = !sending,
                    onSkip = { counted { actions.skip(card.requestId) } },
                    onSubmit = { counted { actions.submit(card.requestId) } },
                )
            }
        }
    }
}

@Composable
private fun QuestionHead(
    card: Question,
    remaining: String,
) {
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
        WaitingBadge(if (card.optionsCount == 0) "等你答" else "等你选")
        Text(
            text = card.header.withVisibleMarks(),
            style = VelaType.label,
            color = VelaColors.primary,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f),
        )
        Text(text = remaining, style = VelaType.caption, color = VelaColors.textSecondary, maxLines = 1)
    }
}

/** 「跳过」占满一行;多选时右边多一个「提交」(选了或写了才点得了),两个等宽 */
@Composable
private fun QuestionButtons(
    multiple: Boolean,
    canSubmit: Boolean,
    enabled: Boolean,
    onSkip: () -> Unit,
    onSubmit: () -> Unit,
) {
    Row(Modifier.fillMaxWidth().padding(top = DesignTokens.Spacing.xs.dp), Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
        CapsuleButton(text = "跳过", onClick = onSkip, modifier = Modifier.weight(1f), enabled = enabled, wide = true)
        if (multiple) {
            CapsuleButton(
                text = "提交",
                onClick = onSubmit,
                modifier = Modifier.weight(1f),
                background = VelaColors.greenTint,
                enabled = enabled && canSubmit,
                wide = true,
            )
        }
    }
}

/** 剩余时间的钟多久走一格 */
private const val TICK_MS = 30_000L
