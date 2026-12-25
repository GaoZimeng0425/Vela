package com.gaozimeng.vela.android.ui

import android.widget.Toast
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.LayoutCoordinates
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.approvals.withVisibleMarks
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.ApprovalRequest
import com.gaozimeng.vela.android.ui.components.CapsuleButton
import com.gaozimeng.vela.android.ui.components.CodeBlock
import com.gaozimeng.vela.android.ui.components.rememberHaptics
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.TouchTarget
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType

/**
 * 放行的几样零件,对话页的放行卡([ApprovalCard])与任务卡上的放行条([TaskApprovalBar])共用
 * (docs/design/approval-card.md「手机上的放行卡」):要看一眼的命令、范围说明与几粒按钮。
 */

/** 命令最多露出这么多行,再长的在块里滚:按钮一直在卡内 */
internal const val APPROVAL_COMMAND_LINES = 6

/** 要放行的那条命令;没有就不出 */
@Composable
internal fun ApprovalCommand(command: String) {
    if (command.isNotEmpty()) CodeBlock(text = command.withVisibleMarks(), visibleLines = APPROVAL_COMMAND_LINES)
}

/**
 * 要放行的东西至少露出这么高才算看过:一整行命令连上下内边距那么高,露一条边认不出是什么。
 * 整块比这矮的,要露整块。
 */
private val CommandSeenHeight = TouchTarget - DesignTokens.Spacing.sm.dp

/** 这张卡要放行的东西(命令;没有命令的是问的话)眼前还看不看得见:露得不够 [CommandSeenHeight],它的按钮点了不算 */
internal class CommandSight {
    /** 盯着的那一块;量在点的那一刻,放行区自己变高变矮、那一块没挪位也算得准 */
    var block: LayoutCoordinates? = null
    var enough = 0f

    val seen: Boolean
        get() {
            val at = block?.takeIf { it.isAttached } ?: return true
            // 半个像素的余量:裁切后的高是浮点算出来的
            return at.boundsInWindow().height >= minOf(at.size.height.toFloat(), enough) - 0.5f
        }
}

/**
 * 卡上要看的几样,次序:问的话、范围说明、命令块。有命令的,按钮紧跟命令——字放大、地方矮时,
 * 滚到看得见按钮,命令还在眼前。没有命令的,要看的是问的话:先读问题再读范围,离按钮远了点不动有提示。
 * [sight] 盯着要放行的那一块(命令;没有命令的是问的话)。
 */
@Composable
internal fun ApprovalAsked(
    request: ApprovalRequest,
    sight: CommandSight,
) {
    val command = request.command
    sight.enough = with(LocalDensity.current) { CommandSeenHeight.toPx() }
    val watched = Modifier.onGloballyPositioned { sight.block = it }.testTag("approval-asked")
    Text(
        text = request.question.withVisibleMarks(),
        style = VelaType.body,
        color = VelaColors.primary,
        modifier = if (command.isEmpty()) watched else Modifier,
    )
    ApprovalScopes(request)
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
    Column(verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp)) {
        scopes.forEach { Text(text = it.withVisibleMarks(), style = VelaType.caption, color = VelaColors.primary) }
    }
}

/**
 * 卡底的选择:一行两粒、占满;最长的那个标签半行放不下(字放大、屏窄)就一粒一行,不把字折成两行。
 * 按下到回复回来之前([enabled] 为假)几粒一起变灰、不可点;刚出现、刚被挪了位时点了不算([AnswerGate])。
 * 要放行的那件事在眼前露得不够([sight])时点了也不算,说一声让人先看。
 */
@Composable
internal fun ApprovalActions(
    request: ApprovalRequest,
    enabled: Boolean,
    onAnswer: (ApprovalDecision) -> Unit,
    modifier: Modifier = Modifier,
    sight: CommandSight? = null,
) {
    val room = LocalApprovalRoomKept.current
    val above = with(LocalDensity.current) { (CommandSeenHeight + DesignTokens.Spacing.sm.dp).roundToPx() }
    // 量到的按钮高度另记一份:编号换了、高度没变时不一定重新量,新编号也得记上
    val measured = remember { intArrayOf(0) }
    DisposableEffect(room, request.requestId) {
        if (measured[0] > 0) room?.need(request.requestId, above + measured[0])
        onDispose { room?.gone(request.requestId) }
    }
    val haptics = rememberHaptics()
    val gate = rememberAnswerGate()
    val context = LocalContext.current
    val answer: (ApprovalDecision) -> Unit = answer@{ decision ->
        if (!gate.counts) return@answer
        if (sight?.seen == false) {
            haptics.reject()
            val unseen = if (request.command.isEmpty()) "问话" else "命令"
            Toast.makeText(context, "先看一眼上面的$unseen", Toast.LENGTH_SHORT).show()
            return@answer
        }
        if (decision == ApprovalDecision.APPROVAL_DECISION_DENY) haptics.reject() else haptics.confirm()
        onAnswer(decision)
    }
    val onHeight: (Int) -> Unit = {
        measured[0] = it
        room?.need(request.requestId, above + it)
    }
    PairedRows(modifier.fillMaxWidth().answerGate(gate), onHeight = onHeight) {
        choicesOf(request).forEach { choice ->
            CapsuleButton(
                text = choice.label,
                onClick = { answer(choice.decision) },
                background = choice.background,
                tint = choice.tint,
                enabled = enabled,
                wide = true,
            )
        }
    }
}

/**
 * 一行两个、平分宽度,落单的那个占满整行;只要有一个的内容半行放不下,就全部一个一行。
 * 量的是每个孩子不折行时要多宽,所以字号、屏宽怎么变都算得准。
 */
@Composable
private fun PairedRows(
    modifier: Modifier = Modifier,
    onHeight: (Int) -> Unit = {},
    content: @Composable () -> Unit,
) {
    Layout(content = content, modifier = modifier) { measurables, constraints ->
        val gap = DesignTokens.Spacing.sm.dp.roundToPx()
        val width = constraints.maxWidth
        val half = (width - gap) / 2
        val pairs = measurables.all { it.maxIntrinsicWidth(Constraints.Infinity) <= half }
        val rows =
            measurables.chunked(if (pairs) 2 else 1).map { row ->
                val each = (width - gap * (row.size - 1)) / row.size
                row.map { it.measure(Constraints.fixedWidth(each)) }
            }
        val heights = rows.map { row -> row.maxOf { it.height } }
        val height = heights.sum() + gap * (rows.size - 1).coerceAtLeast(0)
        onHeight(height)
        layout(width, height) {
            var y = 0
            rows.forEachIndexed { index, row ->
                var x = 0
                row.forEach {
                    it.placeRelative(x, y)
                    x += it.width + gap
                }
                y += heights[index] + gap
            }
        }
    }
}
