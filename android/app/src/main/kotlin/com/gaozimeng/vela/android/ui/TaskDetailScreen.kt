package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.gaozimeng.vela.android.approvals.ApprovalHold
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.ApprovalRequest
import com.gaozimeng.vela.android.proto.TaskCard
import com.gaozimeng.vela.android.tasks.TaskBoardModel
import com.gaozimeng.vela.android.tasks.TaskKinship
import com.gaozimeng.vela.android.tasks.TaskLineage
import com.gaozimeng.vela.android.tasks.taskMetaLine
import com.gaozimeng.vela.android.tasks.taskUsageLine
import com.gaozimeng.vela.android.ui.components.GlassCard
import com.gaozimeng.vela.android.ui.components.PageHeader
import com.gaozimeng.vela.android.ui.components.Skeleton
import com.gaozimeng.vela.android.ui.components.SkeletonBlock
import com.gaozimeng.vela.android.ui.components.SkeletonLines
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.TouchTarget
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType

/**
 * 卡详情(整页):最上面「现在」这一步,再是说明与元信息、等放行时的放行条;步骤收成几句,点开才逐步列
 * (带 call_id 的可点开全文,经手记录跟在后面);底下「停下」与「捎句话」([TaskDetailBar])。点开时取整份(GetTask,流上只有最近 20 步);取到之前先用
 * 流上的卡垫着,没垫的就「读取中」。
 */
@Composable
fun TaskDetailScreen(
    model: TaskBoardModel,
    taskId: String,
    modifier: Modifier = Modifier,
    now: Long = System.currentTimeMillis(),
    onBack: (() -> Unit)? = null,
    pendingApproval: ApprovalRequest? = null,
    onAnswerApproval: ((ApprovalDecision) -> Unit)? = null,
    hold: ApprovalHold? = null,
    /** 点「由…派出」与「它派出的」那几行:进那件的详情 */
    onOpenTask: (String) -> Unit = {},
    answering: Boolean = false,
    /** 是不是最上面那页:一步的全文与本地提示只有它出(一叠详情共用一份状态) */
    onTop: Boolean = true,
    /** 连着 Mac 没有:只决定捎话发出后那一声怎么说 */
    online: Boolean = true,
    disconnected: Boolean = false,
    /** 捎话:交给对话页那条发话;null 就不出「捎句话」 */
    onNote: ((String) -> Unit)? = null,
) {
    LaunchedEffect(taskId) { model.openTask(taskId) }
    val state by model.tasks.collectAsStateWithLifecycle()
    val details by model.details.collectAsStateWithLifecycle()
    val misses by model.detailMisses.collectAsStateWithLifecycle()
    val stepDetail by model.stepDetail.collectAsStateWithLifecycle()
    val notice by model.notice.collectAsStateWithLifecycle()
    val stopping by model.stopping.collectAsStateWithLifecycle()

    val loadFailed = taskId in misses
    val streamCard = state.cards.firstOrNull { it.taskId == taskId } ?: state.olderFinished.firstOrNull { it.taskId == taskId }
    val card = details[taskId] ?: streamCard
    val lineage = remember(state.cards, state.olderFinished) { TaskLineage(state) }

    Box(modifier.fillMaxSize().background(VelaColors.backdrop)) {
        Column(Modifier.fillMaxSize().statusBarsPadding()) {
            PageHeader(
                title = "任务",
                onBack = onBack,
            )
            if (card == null && !loadFailed) {
                TaskDetailSkeleton(Modifier.padding(horizontal = DesignTokens.Spacing.lg.dp))
            } else if (card == null) {
                Text(
                    text = "读不出这件任务的详情。",
                    style = VelaType.body,
                    color = VelaColors.textSecondary,
                    modifier = Modifier.padding(DesignTokens.Spacing.xl.dp),
                )
            } else {
                // 换一件就是一张新页:滚动位置不沿用上一件的
                key(taskId) {
                    TaskDetailList(
                        card = card,
                        now = now,
                        loadedFull = details.containsKey(taskId),
                        loadFailed = loadFailed,
                        pendingApproval = pendingApproval,
                        onAnswerApproval = onAnswerApproval,
                        hold = hold,
                        onStop = { model.stop(taskId) },
                        onOpenStep = { callId -> model.openStep(taskId, callId) },
                        modifier = Modifier.weight(1f),
                        kinship = lineage.kinship(card),
                        onOpenTask = onOpenTask,
                        stopping = taskId in stopping,
                        answering = answering,
                        online = online,
                        disconnected = disconnected,
                        onNote = onNote,
                        onTop = onTop,
                    )
                }
            }
        }

        notice?.takeIf { onTop }?.let { value ->
            TaskNoticeBar(
                notice = value,
                onDismiss = model::dismissNotice,
                modifier =
                Modifier
                    .align(Alignment.BottomCenter)
                    .navigationBarsPadding()
                    // 让出底下那一排按钮
                    .padding(bottom = TouchTarget + DesignTokens.Spacing.lg.dp)
                    .padding(DesignTokens.Spacing.lg.dp),
            )
        }

        // 点开的一步:底部弹层
        TaskStepDetailHost(detail = stepDetail.takeIf { onTop }, onClose = model::closeStep)
    }
}

@Composable
internal fun TaskDetailList(
    card: TaskCard,
    now: Long,
    loadedFull: Boolean,
    loadFailed: Boolean,
    pendingApproval: ApprovalRequest?,
    onAnswerApproval: ((ApprovalDecision) -> Unit)?,
    onStop: (() -> Unit)?,
    onOpenStep: (String) -> Unit,
    modifier: Modifier = Modifier,
    kinship: TaskKinship = TaskKinship.None,
    onOpenTask: (String) -> Unit = {},
    stopping: Boolean = false,
    answering: Boolean = false,
    online: Boolean = true,
    disconnected: Boolean = false,
    onNote: ((String) -> Unit)? = null,
    onTop: Boolean = true,
    hold: ApprovalHold? = null,
) {
    var expanded by rememberSaveable(card.taskId) { mutableStateOf(false) }
    Column(modifier.fillMaxWidth()) {
        LazyColumn(
            modifier = Modifier.weight(1f).fillMaxWidth(),
            contentPadding =
            PaddingValues(
                start = DesignTokens.Spacing.lg.dp,
                end = DesignTokens.Spacing.lg.dp,
                top = DesignTokens.Spacing.xs.dp,
                bottom = DesignTokens.Spacing.xxl.dp,
            ),
            verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
        ) {
            item(key = "now") { TaskNowCard(card, kinship) }
            item(key = "head") {
                GlassCard(Modifier.fillMaxWidth()) {
                    Text(
                        text = card.instruction.ifBlank { card.taskId },
                        style = VelaType.bodyStrong,
                        color = VelaColors.primary,
                    )
                    Spacer(Modifier.height(DesignTokens.Spacing.xs.dp))
                    Text(
                        text = taskMetaLine(card, now),
                        style = VelaType.caption,
                        color = VelaColors.textSecondary,
                    )
                    kinship.dispatcherLine?.let { line ->
                        Spacer(Modifier.height(DesignTokens.Spacing.xs.dp))
                        val parent = kinship.dispatcherId
                        TaskKinshipLine(
                            text = line,
                            color = if (parent == null) VelaColors.textSecondary else VelaColors.primary,
                            onClick = parent?.let { { onOpenTask(it) } },
                        )
                    }
                    if (kinship.leftoverLine != null) {
                        Spacer(Modifier.height(DesignTokens.Spacing.sm.dp))
                        key(card.taskId) { TaskLeftover(kinship, onStop, stopping = stopping) }
                    }
                    if (card.hasUsage()) {
                        Spacer(Modifier.height(DesignTokens.Spacing.xs.dp))
                        Text(text = taskUsageLine(card.usage), style = VelaType.caption, color = VelaColors.textTertiary)
                    }
                    CardApproval(card.taskId, hold, pendingApproval, now, onAnswerApproval, answering)
                }
            }
            // 整份还没到、流上的卡又只带了部分步进:说一声(取不到就照实说)
            if (!loadedFull && card.stepsList.size < card.stepCount) {
                item(key = "loading-steps") {
                    if (loadFailed) {
                        Text(text = "整份没取到,这里只有流上最近的步骤。", style = VelaType.caption, color = VelaColors.textTertiary)
                    } else {
                        Skeleton(label = "正在取全部步骤") { SkeletonLines(listOf(0.dp, 60.dp)) }
                    }
                }
            }
            kinship.sectionTitle?.let { title ->
                item(key = "children-header") {
                    Text(text = title, style = VelaType.label, color = VelaColors.textSecondary)
                }
                items(kinship.listed, key = { "c-${it.taskId}" }) { child ->
                    TaskChildRow(child = child, onOpen = { onOpenTask(child.taskId) })
                }
                kinship.moreLine?.let { more ->
                    item(key = "children-more") {
                        Text(text = more, style = VelaType.caption, color = VelaColors.textTertiary)
                    }
                }
            }
            if (card.stepsList.isEmpty() && card.handlingsList.isEmpty()) {
                item(key = "steps-empty") {
                    Text(text = "还没有步骤。", style = VelaType.caption, color = VelaColors.textTertiary)
                }
            } else {
                item(key = "steps-summary") { TaskStepsCard(card, expanded = expanded, onToggle = { expanded = !expanded }, partial = !loadedFull) }
            }
            if (expanded) {
                items(card.stepsList, key = { "s-${it.seq}" }) { step ->
                    val callId = step.callId
                    TaskStepRow(
                        step = step,
                        onOpen = if (callId.isNotEmpty()) {
                            { onOpenStep(callId) }
                        } else {
                            null
                        },
                    )
                }
                if (card.handlingsList.isNotEmpty()) {
                    item(key = "handlings-header") {
                        Spacer(Modifier.height(DesignTokens.Spacing.sm.dp))
                        TaskSectionHeader(text = "经手", count = card.handlingsList.size)
                    }
                    items(card.handlingsList, key = { "h-${it.seq}" }) { handling ->
                        TaskHandlingRow(handling = handling)
                    }
                }
            }
        }
        key(card.taskId) {
            TaskDetailBar(card = card, onStop = onStop, stopping = stopping, online = online, onNote = onNote, onTop = onTop, disconnected = disconnected)
        }
    }
}

/** 这件任务的卡还没取到:详情页上头两张卡(这一步、说明)的样子 */
@Composable
private fun TaskDetailSkeleton(modifier: Modifier = Modifier) {
    Skeleton(label = "正在读任务", modifier = modifier, spacing = DesignTokens.Spacing.sm.dp) {
        SkeletonBlock(SkeletonNowHeight, DesignTokens.Radius.md, Modifier.fillMaxWidth())
        SkeletonBlock(SkeletonHeadHeight, DesignTokens.Radius.md, Modifier.fillMaxWidth())
    }
}

private val SkeletonNowHeight = 72.dp
private val SkeletonHeadHeight = 112.dp
