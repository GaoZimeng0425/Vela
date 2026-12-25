package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.approvals.withVisibleMarks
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
import com.gaozimeng.vela.android.tasks.currentStepText
import com.gaozimeng.vela.android.tasks.instantText
import com.gaozimeng.vela.android.tasks.stepLine
import com.gaozimeng.vela.android.tasks.taskMetaLine
import com.gaozimeng.vela.android.tasks.taskUsageLine
import com.gaozimeng.vela.android.ui.components.GlassCard
import com.gaozimeng.vela.android.ui.components.IconAction
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.iconSize

/**
 * 任务卡与它的零件(DESIGN.md「Mobile (Android)」、docs/design/task-card.md):
 * 看板上的一张卡、状态徽标、放行条(与 Mac 的放行卡同一套零件,小一号,docs/design/approval-card.md)、
 * 步进行、经手记录(一步的全文在 TaskStepDetail.kt)。列名、失败那句、经手那句话都是 Mac 下发的,手机照着显示。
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
 * 放行条:徽标、剩余时间与「⋯」一行,问的话、命令块,底下拒绝与放行两粒;「始终允许」收在「⋯」里。
 * 零件与对话页的放行卡同一套([ApprovalActions]),剩余时间从截止时刻与 [now] 算。
 * [answering]:答了、回复还没回来,几粒按钮点不了。同一件任务接着挂出下一张时整条换新的:
 * 连点的第二下、按着没松的那一下,都落不到下一张上。
 */
@Composable
fun TaskApprovalBar(
    request: ApprovalRequest,
    now: Long,
    onAnswer: (ApprovalDecision) -> Unit,
    modifier: Modifier = Modifier,
    answering: Boolean = false,
) {
    key(request.requestId) {
        var moreOpen by rememberSaveable { mutableStateOf(false) }
        Column(modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
                TaskBadge(column = TaskColumn.TASK_COLUMN_AWAITING_APPROVAL, label = "待放行")
                Text(
                    text = remainingText(request.deadlineMs, now),
                    style = VelaType.caption,
                    color = VelaColors.textSecondary,
                    modifier = Modifier.weight(1f),
                )
                ApprovalMore(request = request, open = moreOpen, onToggle = { moreOpen = !moreOpen })
            }
            Text(text = request.question.withVisibleMarks(), style = VelaType.body, color = VelaColors.primary)
            ApprovalCommand(request.command)
            ApprovalActions(request = request, moreOpen = moreOpen, enabled = !answering, onAnswer = onAnswer)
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
    answering: Boolean = false,
) {
    val stopStep = rememberTwoStep()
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
                // 停止键变成「真的停掉」时占掉徽标的地方:说明那几行不被挤窄
                if (!stopStep.armed) TaskBadge(column = card.column, label = card.columnLabel)
                if (onStop != null) {
                    StopTwice(step = stopStep, enabled = !stopping, onStop = onStop) { press ->
                        IconAction(
                            icon = MaterialSymbols.StopCircle,
                            contentDescription = kinship.stopHint,
                            onClick = press,
                            enabled = !stopping,
                        )
                    }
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
                TaskApprovalBar(request = pendingApproval, now = now, onAnswer = onAnswerApproval, answering = answering)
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
    answeringIds: Set<String> = emptySet(),
) {
    Column(modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
            Text(text = group.label.ifBlank { "任务" }, style = VelaType.label, color = VelaColors.textSecondary)
            Text(text = "${group.cards.size}", style = VelaType.caption, color = VelaColors.textTertiary)
        }
        group.cards.forEach { card ->
            // 按任务号认卡:前面的卡走了、换了次序,停止键的两下、「⋯」的开合都跟着自己那件,不落到顶上来的那张
            key(card.taskId) {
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
                    answering = pending?.requestId in answeringIds,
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
