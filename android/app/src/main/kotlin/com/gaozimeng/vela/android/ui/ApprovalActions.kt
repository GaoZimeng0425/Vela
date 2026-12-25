package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.approvals.withVisibleMarks
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.ApprovalRequest
import com.gaozimeng.vela.android.ui.components.CapsuleButton
import com.gaozimeng.vela.android.ui.components.CodeBlock
import com.gaozimeng.vela.android.ui.components.rememberHaptics
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType

/**
 * 放行的几样零件,对话页的放行卡([ApprovalCard])与任务卡上的放行条([TaskApprovalBar])共用
 * (docs/design/approval-card.md「手机上的放行卡」):要看一眼的命令、范围说明与几粒按钮。
 */

/** 命令最多露出这么多行,再长的在块里滚:按钮一直在卡内 */
internal const val APPROVAL_COMMAND_LINES = 6

private const val BUTTONS_PER_ROW = 2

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

/** 卡底的一粒:答什么、写什么、什么颜色 */
private class Choice(
    val decision: ApprovalDecision,
    val label: String,
    val background: Color = VelaColors.fillHover,
    val tint: Color = VelaColors.primary,
)

/** 这张卡给得出的几粒,次序照 Mac:拒绝 / 始终允许 / 本次一直同意 / 放行 */
private fun choicesOf(request: ApprovalRequest): List<Choice> =
    listOfNotNull(
        Choice(ApprovalDecision.APPROVAL_DECISION_DENY, "拒绝"),
        Choice(ApprovalDecision.APPROVAL_DECISION_ALWAYS, "始终允许", VelaColors.amberTint, VelaColors.amber)
            .takeIf { request.hasAlwaysScope() },
        Choice(ApprovalDecision.APPROVAL_DECISION_ALLOW_CONVERSATION, "本次一直同意", tint = VelaColors.green)
            .takeIf { request.hasConversationScope() },
        Choice(ApprovalDecision.APPROVAL_DECISION_ALLOW, "放行", VelaColors.greenTint, VelaColors.green)
            .takeUnless { request.onceNotOffered },
    )

/** 记多大范围,点之前看得到:一种一句,次序同按钮,整句显示不截断 */
@Composable
private fun ApprovalScopes(request: ApprovalRequest) {
    val scopes =
        listOfNotNull(
            request.alwaysScope.takeIf { request.hasAlwaysScope() },
            request.conversationScope.takeIf { request.hasConversationScope() },
        )
    if (scopes.isEmpty()) return
    Column(
        modifier = Modifier.padding(bottom = DesignTokens.Spacing.sm.dp),
        verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp),
    ) {
        scopes.forEach { Text(text = it.withVisibleMarks(), style = VelaType.caption, color = VelaColors.primary) }
    }
}

/**
 * 卡底的选择:范围说明在上,几粒按钮在下,一行至多两粒、占满;一行放不下两粒(字放大、屏窄)就一粒一行,不截字。
 * 按下到回复回来之前([enabled] 为假)几粒一起变灰、不可点;刚出现、刚被挪了位时点了不算([AnswerGate])。
 */
@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun ApprovalActions(
    request: ApprovalRequest,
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
        ApprovalScopes(request)
        FlowRow(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
            verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
            maxItemsInEachRow = BUTTONS_PER_ROW,
        ) {
            choicesOf(request).forEach { choice ->
                CapsuleButton(
                    text = choice.label,
                    onClick = { answer(choice.decision) },
                    // 最小宽度按整句字算:放不下就换到下一行,而不是把字挤成两截
                    modifier = Modifier.width(IntrinsicSize.Max).weight(1f),
                    background = choice.background,
                    tint = choice.tint,
                    enabled = enabled,
                    wide = true,
                )
            }
        }
    }
}
