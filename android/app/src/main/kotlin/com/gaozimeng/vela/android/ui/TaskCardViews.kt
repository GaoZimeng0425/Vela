package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.ApprovalRequest
import com.gaozimeng.vela.android.proto.TaskCard
import com.gaozimeng.vela.android.proto.TaskColumn
import com.gaozimeng.vela.android.proto.TaskHandling
import com.gaozimeng.vela.android.proto.TaskStep
import com.gaozimeng.vela.android.tasks.TaskColumnGroup
import com.gaozimeng.vela.android.tasks.TaskKinship
import com.gaozimeng.vela.android.tasks.TaskLineage
import com.gaozimeng.vela.android.tasks.TaskNotice
import com.gaozimeng.vela.android.tasks.TaskStepDetail
import com.gaozimeng.vela.android.tasks.currentStepText
import com.gaozimeng.vela.android.tasks.instantText
import com.gaozimeng.vela.android.tasks.stepLine
import com.gaozimeng.vela.android.tasks.stepUsageLine
import com.gaozimeng.vela.android.tasks.taskMetaLine
import com.gaozimeng.vela.android.tasks.taskUsageLine
import com.gaozimeng.vela.android.ui.components.CapsuleButton
import com.gaozimeng.vela.android.ui.components.CodeBlock
import com.gaozimeng.vela.android.ui.components.GlassCard
import com.gaozimeng.vela.android.ui.components.IconAction
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.HighlightInset
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.iconSize

/**
 * 任务卡与它的零件(DESIGN.md「Mobile (Android)」、docs/design/task-card.md):
 * 看板上的一张卡、状态徽标、放行条(与 Mac 的放行卡同一套零件,小一号,docs/design/approval-card.md)、
 * 步进行、经手记录、底部弹层的步全文。列名、失败那句、经手那句话都是 Mac 下发的,手机照着显示。
 */

/** 状态徽标的用色(Mac 任务卡同一套:等放行琥珀、进行中与已派蓝、完成绿、失败红、已停止不用色) */
private fun badgeColors(column: TaskColumn): Pair<Color, Color> =
    when (column) {
        TaskColumn.TASK_COLUMN_AWAITING_APPROVAL -> VelaColors.amber to VelaColors.amberTint
        TaskColumn.TASK_COLUMN_RUNNING, TaskColumn.TASK_COLUMN_DISPATCHED -> VelaColors.blue to VelaColors.blueTint
        TaskColumn.TASK_COLUMN_COMPLETED -> VelaColors.green to VelaColors.greenTint
        TaskColumn.TASK_COLUMN_FAILED -> VelaColors.red to VelaColors.redTint
        TaskColumn.TASK_COLUMN_STOPPED, TaskColumn.TASK_COLUMN_UNSPECIFIED, TaskColumn.UNRECOGNIZED ->
            VelaColors.textSecondary to Color.Transparent
    }

/** 状态徽标:一粒胶囊里的一个词,字与底同色;已停止不用色(字是说明文字的灰) */
@Composable
private fun TaskBadge(
    column: TaskColumn,
    label: String,
    modifier: Modifier = Modifier,
) {
    val (foreground, background) = badgeColors(column)
    Text(
        text = label.ifBlank { "—" },
        style = VelaType.label,
        color = foreground,
        modifier =
        modifier
            .clip(RoundedCornerShape(DesignTokens.Radius.full.dp))
            .background(background)
            .padding(horizontal = DesignTokens.Spacing.sm.dp, vertical = DesignTokens.Spacing.xs.dp),
    )
}

/**
 * 放行条:问的话、命令块、范围说明、一排按钮(拒绝在最左、放行在最右、「始终允许」夹在中间,
 * 说不清范围的不出中间那个)。按钮是全应用共用的胶囊按钮,剩余时间从截止时刻与 [now] 算。
 */
@Composable
fun TaskApprovalBar(
    request: ApprovalRequest,
    now: Long,
    onAnswer: (ApprovalDecision) -> Unit,
    modifier: Modifier = Modifier,
) {
    Column(modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
            TaskBadge(column = TaskColumn.TASK_COLUMN_AWAITING_APPROVAL, label = "待放行")
            Text(text = remainingText(request.deadlineMs, now), style = VelaType.caption, color = VelaColors.textSecondary)
        }
        Text(text = request.question, style = VelaType.body, color = VelaColors.primary)
        if (request.command.isNotEmpty()) CodeBlock(text = request.command)
        if (request.hasAlwaysScope()) {
            Text(text = request.alwaysScope, style = VelaType.caption, color = VelaColors.textSecondary)
        }
        Row(horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
            val weight = Modifier.weight(1f)
            CapsuleButton(
                text = "拒绝",
                onClick = { onAnswer(ApprovalDecision.APPROVAL_DECISION_DENY) },
                modifier = weight,
            )
            if (request.hasAlwaysScope()) {
                CapsuleButton(
                    text = "始终允许",
                    onClick = { onAnswer(ApprovalDecision.APPROVAL_DECISION_ALWAYS) },
                    modifier = weight,
                    background = VelaColors.amberTint,
                    tint = VelaColors.amber,
                )
            }
            CapsuleButton(
                text = "放行",
                onClick = { onAnswer(ApprovalDecision.APPROVAL_DECISION_ALLOW) },
                modifier = weight,
                background = VelaColors.greenTint,
                tint = VelaColors.green,
            )
        }
    }
}

/** 到截止还剩多久的人话;过了时限(Mac 按拒绝收尾之前)就照实说 */
private fun remainingText(
    deadlineMs: Long,
    now: Long,
): String {
    val remaining = deadlineMs - now
    if (remaining <= 0) return "已超时,等 Mac 收尾"
    val minutes = remaining / 60_000
    return when {
        minutes >= 60 -> "剩 ${minutes / 60} 时 ${minutes % 60} 分"
        minutes >= 1 -> "剩 $minutes 分"
        else -> "剩 ${remaining / 1_000} 秒"
    }
}

/** 看板上的一张卡:说明、类型、谁在做、步数、用时、在跑时的当前这一步、结论或失败那句、用量;等放行时卡上出放行条 */
@Composable
fun TaskCardView(
    card: TaskCard,
    now: Long,
    onOpen: () -> Unit,
    modifier: Modifier = Modifier,
    onStop: (() -> Unit)? = null,
    pendingApproval: ApprovalRequest? = null,
    onAnswerApproval: ((ApprovalDecision) -> Unit)? = null,
    kinship: TaskKinship = TaskKinship.None,
    onStopLeftover: (() -> Unit)? = null,
    stopping: Boolean = false,
) {
    PressTarget(onClick = onOpen, modifier = modifier.fillMaxWidth()) {
        GlassCard(Modifier.fillMaxWidth()) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) {
                    Text(
                        text = card.instruction.ifBlank { card.taskId },
                        style = VelaType.body,
                        color = VelaColors.primary,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                    )
                    Spacer(Modifier.height(DesignTokens.Spacing.xs.dp))
                    Text(
                        text = taskMetaLine(card, now),
                        style = VelaType.caption,
                        color = VelaColors.textSecondary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                TaskBadge(column = card.column, label = card.columnLabel)
                if (onStop != null) {
                    IconAction(
                        icon = MaterialSymbols.StopCircle,
                        contentDescription = kinship.stopHint,
                        onClick = onStop,
                        enabled = !stopping,
                    )
                }
            }
            kinship.dispatcherLine?.let {
                Spacer(Modifier.height(DesignTokens.Spacing.xs.dp))
                TaskKinshipLine(it)
            }
            // 在跑:当前这一步在做什么;在等下级时写在等哪几件
            (kinship.waitingLine ?: currentStepText(card))?.let {
                Spacer(Modifier.height(DesignTokens.Spacing.xs.dp))
                Text(
                    text = it,
                    style = VelaType.caption,
                    color = VelaColors.textSecondary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            val failureLine = if (card.hasFailure()) card.failure.text else ""
            when {
                failureLine.isNotEmpty() -> CardLine(failureLine, VelaColors.red)

                card.conclusion.isNotEmpty() -> CardLine(card.conclusion, VelaColors.primary)

                else -> Unit
            }
            if (kinship.leftoverLine != null) {
                Spacer(Modifier.height(DesignTokens.Spacing.xs.dp))
                TaskLeftover(kinship, onStopLeftover, stopping = stopping)
            }
            if (card.hasUsage()) {
                Spacer(Modifier.height(DesignTokens.Spacing.xs.dp))
                Text(
                    text = taskUsageLine(card.usage),
                    style = VelaType.caption,
                    color = VelaColors.textTertiary,
                )
            }
            // 等放行:卡上出放行条(同一件任务一次只挂一张,按任务号对上)
            if (pendingApproval != null && onAnswerApproval != null && pendingApproval.taskId == card.taskId) {
                Spacer(Modifier.height(DesignTokens.Spacing.sm.dp))
                TaskApprovalBar(request = pendingApproval, now = now, onAnswer = onAnswerApproval)
            }
        }
    }
}

/** 卡上的一句(结论或失败那句) */
@Composable
private fun CardLine(
    text: String,
    color: Color,
) {
    Spacer(Modifier.height(DesignTokens.Spacing.xs.dp))
    Text(
        text = text,
        style = VelaType.body,
        color = color,
        maxLines = 3,
        overflow = TextOverflow.Ellipsis,
    )
}

/** 看板的一节:一列的组头(列名与张数)加这一列的卡。[pendings] 按任务号对到各自的卡上出放行条 */
@Composable
fun TaskColumnSection(
    group: TaskColumnGroup,
    now: Long,
    onOpenTask: (String) -> Unit,
    onStopTask: (String) -> Unit,
    modifier: Modifier = Modifier,
    pendings: List<ApprovalRequest> = emptyList(),
    onAnswer: ((ApprovalRequest, ApprovalDecision) -> Unit)? = null,
    lineage: TaskLineage = TaskLineage(group.cards),
    stopping: Set<String> = emptySet(),
) {
    Column(modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
            Text(text = group.label.ifBlank { "任务" }, style = VelaType.label, color = VelaColors.textSecondary)
            Text(text = "${group.cards.size}", style = VelaType.caption, color = VelaColors.textTertiary)
        }
        group.cards.forEach { card ->
            val pending = pendings.firstOrNull { it.taskId == card.taskId }
            TaskCardView(
                card = card,
                now = now,
                onOpen = { onOpenTask(card.taskId) },
                onStop = if (isUnfinished(card.column)) {
                    { onStopTask(card.taskId) }
                } else {
                    null
                },
                kinship = lineage.kinship(card),
                onStopLeftover = { onStopTask(card.taskId) },
                stopping = card.taskId in stopping,
                pendingApproval = pending,
                onAnswerApproval = if (pending != null && onAnswer != null) {
                    val request = pending
                    { decision: ApprovalDecision -> onAnswer(request, decision) }
                } else {
                    null
                },
            )
        }
    }
}

/** 没结束的列(卡上有停止):已派、进行中、等放行 */
internal fun isUnfinished(column: TaskColumn): Boolean =
    column == TaskColumn.TASK_COLUMN_DISPATCHED ||
        column == TaskColumn.TASK_COLUMN_RUNNING ||
        column == TaskColumn.TASK_COLUMN_AWAITING_APPROVAL

/** 一步:状态图标、动作名与说明,没成的写原因(见 [stepLine]);带 call_id 的可点开取真实命令与输出(空的不响应点) */
@Composable
fun TaskStepRow(
    step: TaskStep,
    onOpen: (() -> Unit)?,
    modifier: Modifier = Modifier,
) {
    val line = stepLine(step)
    PressTarget(onClick = { onOpen?.invoke() }, modifier = modifier.fillMaxWidth(), enabled = onOpen != null) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
            activityState(line.state)?.let { ActivityIcon(it) }
            Column(Modifier.weight(1f)) {
                Row(horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
                    Text(text = line.action, style = VelaType.monoCaption, color = VelaColors.primary)
                    if (step.atMs > 0) {
                        Text(text = instantText(step.atMs), style = VelaType.caption, color = VelaColors.textTertiary)
                    }
                }
                if (line.detail.isNotEmpty()) {
                    Text(
                        text = line.detail,
                        style = VelaType.caption,
                        color = VelaColors.textSecondary,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                if (line.reason.isNotEmpty()) {
                    Text(
                        text = line.reason,
                        style = VelaType.caption,
                        color = VelaColors.primary,
                        maxLines = 3,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
            if (onOpen != null) {
                Icon(
                    imageVector = MaterialSymbols.ChevronRight,
                    contentDescription = "看这一步的全文",
                    tint = VelaColors.textTertiary,
                    modifier = Modifier.size(iconSize(DesignTokens.Typography.iconSm)),
                )
            }
        }
    }
}

/** 一笔经手:Mac 写好的那一句,下面是谁与时刻 */
@Composable
fun TaskHandlingRow(
    handling: TaskHandling,
    modifier: Modifier = Modifier,
) {
    Column(modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp)) {
        Text(
            text = handling.text.ifBlank { "第 ${handling.seq} 笔" },
            style = VelaType.caption,
            color = VelaColors.textSecondary,
        )
        Row(horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
            if (handling.actor.isNotEmpty()) {
                Text(text = handling.actor, style = VelaType.caption, color = VelaColors.textTertiary)
            }
            if (handling.atMs > 0) {
                Text(text = instantText(handling.atMs), style = VelaType.caption, color = VelaColors.textTertiary)
            }
        }
    }
}

/** 一节的小标题(「步骤」「经手」):列组头同一副样子 */
@Composable
internal fun TaskSectionHeader(
    text: String,
    count: Int? = null,
    modifier: Modifier = Modifier,
) {
    Row(
        modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
    ) {
        Text(text = text, style = VelaType.label, color = VelaColors.textSecondary)
        if (count != null) {
            Text(text = "$count", style = VelaType.caption, color = VelaColors.textTertiary)
        }
    }
}

/** 本地提示的一行(停止没停成之类):一粒胶囊,点了收 */
@Composable
fun TaskNoticeBar(
    notice: TaskNotice,
    onDismiss: () -> Unit,
    modifier: Modifier = Modifier,
) {
    PressTarget(onClick = onDismiss, modifier = modifier) {
        val shape = RoundedCornerShape(DesignTokens.Radius.full.dp)
        Text(
            text = notice.text,
            style = VelaType.caption,
            color = VelaColors.textSecondary,
            modifier =
            Modifier
                .clip(shape)
                .background(VelaColors.fillHover)
                .border(Hairline, VelaColors.glassEdge, shape)
                .padding(horizontal = DesignTokens.Spacing.lg.dp, vertical = DesignTokens.Spacing.sm.dp),
        )
    }
}

/**
 * 步全文的底部弹层:身后先压暗(玻璃的压暗那档),面板从底上升起,纯黑的底、一圈细边、顶边受光;
 * 全文可以选,下面一行那一步的用量(没报不出)。点身后的暗处或右上角收掉。
 */
@Composable
fun TaskStepDetailSheet(
    detail: TaskStepDetail,
    onClose: () -> Unit,
    modifier: Modifier = Modifier,
) {
    Box(modifier.fillMaxSize()) {
        // 身后的暗:玻璃压暗最深的那一档,不用新造数
        Box(
            Modifier
                .matchParentSize()
                .background(Color(DesignTokens.Colors.Glass.shadeBottom))
                .clickable(onClick = onClose),
        )
        val shape = RoundedCornerShape(topStart = DesignTokens.Radius.lg.dp, topEnd = DesignTokens.Radius.lg.dp)
        Column(
            Modifier
                .align(Alignment.BottomCenter)
                .fillMaxWidth()
                .fillMaxHeight(0.7f)
                .clip(shape)
                .background(VelaColors.backdrop)
                .drawBehind {
                    // 面板顶边受光那一条(GlassCard 同一张方子)
                    val inset = HighlightInset.toPx()
                    drawLine(
                        color = VelaColors.glassHighlight,
                        start = Offset(inset, Hairline.toPx() / 2),
                        end = Offset(size.width - inset, Hairline.toPx() / 2),
                        strokeWidth = Hairline.toPx(),
                    )
                }
                .border(Hairline, VelaColors.glassEdge, shape)
                .padding(DesignTokens.Spacing.lg.dp)
                .navigationBarsPadding(),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(text = "这一步的全文", style = VelaType.bodyStrong, color = VelaColors.primary, modifier = Modifier.weight(1f))
                IconAction(icon = MaterialSymbols.Close, contentDescription = "收起", onClick = onClose)
            }
            Spacer(Modifier.height(DesignTokens.Spacing.sm.dp))
            if (detail.loading) {
                Text(text = "读取中…", style = VelaType.body, color = VelaColors.textSecondary)
            } else {
                Column(Modifier.verticalScroll(rememberScrollState())) {
                    SelectionContainer {
                        Text(text = detail.text, style = VelaType.mono, color = VelaColors.primary)
                    }
                    if (detail.usage != null) {
                        Spacer(Modifier.height(DesignTokens.Spacing.sm.dp))
                        Text(text = stepUsageLine(detail.usage), style = VelaType.caption, color = VelaColors.textTertiary)
                    }
                    Spacer(Modifier.height(DesignTokens.Spacing.xxl.dp))
                }
            }
        }
    }
}
