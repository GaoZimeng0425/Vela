package com.gaozimeng.vela.android.ui

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.approvals.withVisibleMarks
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.ApprovalRequest
import com.gaozimeng.vela.android.ui.components.CapsuleButton
import com.gaozimeng.vela.android.ui.components.CodeBlock
import com.gaozimeng.vela.android.ui.components.IconAction
import com.gaozimeng.vela.android.ui.components.rememberHaptics
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.velaEffects
import com.gaozimeng.vela.android.ui.theme.velaSpatial

/**
 * 放行的几样零件,对话页的放行卡([ApprovalCard])与任务卡上的放行条([TaskApprovalBar])共用
 * (docs/design/approval-card.md「手机上的放行卡」):要看一眼的命令、收在「⋯」里的「始终允许」、拒绝与放行两粒。
 */

/** 命令最多露出这么多行,再长的在块里滚:按钮一直在卡内 */
internal const val APPROVAL_COMMAND_LINES = 6

/** 要放行的那条命令;没有就不出 */
@Composable
internal fun ApprovalCommand(command: String) {
    if (command.isNotEmpty()) CodeBlock(text = command.withVisibleMarks(), visibleLines = APPROVAL_COMMAND_LINES)
}

/** 这张卡要放行的东西(命令;没有命令的是问的话)眼前还看不看得见:整个滚出去了,它的按钮点了不算 */
internal class CommandSight {
    var seen = true
}

/** 问的话与命令块;[sight] 盯着其中要放行的那一块 */
@Composable
internal fun ApprovalAsked(
    question: String,
    command: String,
    sight: CommandSight,
) {
    val watched = Modifier.onGloballyPositioned { sight.seen = it.boundsInWindow().height > 0f }
    Text(
        text = question.withVisibleMarks(),
        style = VelaType.body,
        color = VelaColors.primary,
        modifier = if (command.isEmpty()) watched else Modifier,
    )
    if (command.isNotEmpty()) Box(watched) { ApprovalCommand(command) }
}

/** 卡上的「⋯」:点开露出「始终允许」,再点收起。说不清范围的(没有 alwaysScope)不出 */
@Composable
internal fun ApprovalMore(
    request: ApprovalRequest,
    open: Boolean,
    onToggle: () -> Unit,
    modifier: Modifier = Modifier,
) {
    if (!request.hasAlwaysScope()) return
    IconAction(
        icon = MaterialSymbols.MoreHoriz,
        contentDescription = if (open) "收起更多选择" else "更多选择",
        onClick = onToggle,
        modifier = modifier,
    )
}

/**
 * 卡底的选择:平时只有拒绝与放行两粒,并排占满;「⋯」点开([moreOpen])时上面多出范围说明与「始终允许」。
 * 按下到回复回来之前([enabled] 为假)几粒一起变灰、不可点;刚出现、刚被挪了位时点了不算([AnswerGate])。
 */
@Composable
internal fun ApprovalActions(
    request: ApprovalRequest,
    moreOpen: Boolean,
    enabled: Boolean,
    onAnswer: (ApprovalDecision) -> Unit,
    modifier: Modifier = Modifier,
    sight: CommandSight? = null,
) {
    val haptics = rememberHaptics()
    val gate = rememberAnswerGate()
    val answer: (ApprovalDecision) -> Unit = { decision ->
        if (gate.counts && sight?.seen != false) {
            if (decision == ApprovalDecision.APPROVAL_DECISION_DENY) haptics.reject() else haptics.confirm()
            onAnswer(decision)
        }
    }
    Column(modifier.fillMaxWidth().answerGate(gate)) {
        AnimatedVisibility(
            visible = moreOpen && request.hasAlwaysScope(),
            enter = expandVertically(velaSpatial()) + fadeIn(velaEffects()),
            exit = shrinkVertically(velaSpatial()) + fadeOut(velaEffects()),
        ) {
            Column(Modifier.padding(bottom = DesignTokens.Spacing.sm.dp)) {
                Text(text = request.alwaysScope.withVisibleMarks(), style = VelaType.caption, color = VelaColors.textSecondary)
                CapsuleButton(
                    text = "始终允许",
                    onClick = { answer(ApprovalDecision.APPROVAL_DECISION_ALWAYS) },
                    modifier = Modifier.fillMaxWidth(),
                    background = VelaColors.amberTint,
                    tint = VelaColors.amber,
                    enabled = enabled,
                    wide = true,
                )
            }
        }
        Row(
            horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            CapsuleButton(
                text = "拒绝",
                onClick = { answer(ApprovalDecision.APPROVAL_DECISION_DENY) },
                modifier = Modifier.weight(1f),
                enabled = enabled,
                wide = true,
            )
            CapsuleButton(
                text = "放行",
                onClick = { answer(ApprovalDecision.APPROVAL_DECISION_ALLOW) },
                modifier = Modifier.weight(1f),
                background = VelaColors.greenTint,
                tint = VelaColors.green,
                enabled = enabled,
                wide = true,
            )
        }
    }
}
