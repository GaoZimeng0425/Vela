package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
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
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.ApprovalRequest
import com.gaozimeng.vela.android.proto.TaskCard
import com.gaozimeng.vela.android.tasks.TaskBoardModel
import com.gaozimeng.vela.android.tasks.TaskKinship
import com.gaozimeng.vela.android.tasks.TaskLineage
import com.gaozimeng.vela.android.tasks.TaskState
import com.gaozimeng.vela.android.tasks.boardGroups
import com.gaozimeng.vela.android.tasks.taskMetaLine
import com.gaozimeng.vela.android.tasks.taskUsageLine
import com.gaozimeng.vela.android.ui.components.CapsuleButton
import com.gaozimeng.vela.android.ui.components.GlassCard
import com.gaozimeng.vela.android.ui.components.PageHeader
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType

/**
 * 任务看板页(第 6 步):没结束的卡按「等放行 / 进行中 / 已派」分组排在前面(等放行最前),
 * 已结束的按「完成 / 失败 / 已停止」排在后面,末尾「更早的已结束任务」往下翻。列名是 Mac 下发的。
 * 点卡进卡详情:[onOpenTask] 给了就交给导航(第 7 步接进导航),没给就在本页内翻,详情盖在看板上。
 * [pendingApproval] 与 [onAnswerApproval] 是放行的接线(第 7 步接放行中心):多张卡在等放行时用
 * [pendingApprovals] 与 [onAnswerRequest](按任务号对到各自的卡上,回答时带回那张卡);
 * 单卡的两个参数照旧,给的是预览与页内翻的旧写法。
 */
@Composable
fun TaskBoardScreen(
    model: TaskBoardModel,
    macName: String?,
    modifier: Modifier = Modifier,
    now: Long = System.currentTimeMillis(),
    onBack: (() -> Unit)? = null,
    onOpenTask: ((String) -> Unit)? = null,
    pendingApproval: ApprovalRequest? = null,
    onAnswerApproval: ((ApprovalDecision) -> Unit)? = null,
    pendingApprovals: List<ApprovalRequest> = emptyList(),
    onAnswerRequest: ((ApprovalRequest, ApprovalDecision) -> Unit)? = null,
    /** 答了、回复还没回来的那几张:按钮点不了 */
    answeringIds: Set<String> = emptySet(),
    /** 是不是最上面那页:被别的页盖着时不出本地提示,免得两页各出一遍 */
    onTop: Boolean = true,
) {
    val state by model.tasks.collectAsStateWithLifecycle()
    val notice by model.notice.collectAsStateWithLifecycle()
    val stopping by model.stopping.collectAsStateWithLifecycle()

    // 在等的放行卡与回答的入口:多卡的新写法优先,没给就退回单卡的旧参数
    val pendings = if (pendingApprovals.isNotEmpty()) pendingApprovals else listOfNotNull(pendingApproval)
    val answer: ((ApprovalRequest, ApprovalDecision) -> Unit)? =
        onAnswerRequest
            ?: onAnswerApproval?.let { onAnswer ->
                { request, decision -> onAnswer(decision) }
            }

    // 页内翻详情(导航没接的时候);接了导航就交给外面
    var selected by remember { mutableStateOf<String?>(null) }

    Box(modifier.fillMaxSize().background(VelaColors.backdrop)) {
        Column(Modifier.fillMaxSize().statusBarsPadding()) {
            PageHeader(title = "任务", subtitle = macName, onBack = onBack)
            if (state.cards.isEmpty() && state.olderFinished.isEmpty()) {
                EmptyBoard(modifier = Modifier.weight(1f))
            } else {
                BoardList(
                    state = state,
                    now = now,
                    pendings = pendings,
                    onAnswer = answer,
                    answeringIds = answeringIds,
                    onOpenTask = { taskId ->
                        // 交给导航(整合时)或让详情页自己取整份;这里只记下点开的任务号
                        onOpenTask?.invoke(taskId)
                        selected = taskId
                    },
                    onStopTask = model::stop,
                    stopping = stopping,
                    onLoadOlder = model::loadOlderFinished,
                    modifier = Modifier.weight(1f),
                )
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
                    .padding(DesignTokens.Spacing.lg.dp),
            )
        }

        // 卡详情盖在看板上(整页);导航接了的话详情在导航层,这里不出
        if (onOpenTask == null) {
            selected?.let { taskId ->
                TaskDetailScreen(
                    model = model,
                    taskId = taskId,
                    now = now,
                    onBack = { selected = null },
                    pendingApproval = pendings.firstOrNull { it.taskId == taskId },
                    onAnswerApproval = answer?.let { onAnswer ->
                        val request = pendings.firstOrNull { it.taskId == taskId }
                        request?.let { req -> { decision: ApprovalDecision -> onAnswer(req, decision) } }
                    },
                    modifier = Modifier.fillMaxSize().background(VelaColors.backdrop),
                    onOpenTask = { selected = it },
                )
            }
        }
    }
}

@Composable
private fun EmptyBoard(modifier: Modifier = Modifier) {
    Box(modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
        Text(
            text = "还没有任务。在 Mac 上派一件活,或在这里说一句让它动手,就开始了。",
            style = VelaType.body,
            color = VelaColors.textSecondary,
            textAlign = TextAlign.Center,
            modifier = Modifier.padding(DesignTokens.Spacing.xl.dp),
        )
    }
}

/**
 * 看板的列表:各列的组在前(等放行最前),更早的已结束任务一节在后,末尾有更早的就出「翻更早的」。
 * [onOpenTask] 收点开的任务号:外面记下来翻详情(页内的或导航的)。[pendings] 是在等的放行卡,
 * [onAnswer] 回答时带回那张卡(放行中心按请求编号收)。
 */
@Composable
private fun BoardList(
    state: TaskState,
    now: Long,
    pendings: List<ApprovalRequest>,
    onAnswer: ((ApprovalRequest, ApprovalDecision) -> Unit)?,
    onOpenTask: (String) -> Unit,
    onStopTask: (String) -> Unit,
    onLoadOlder: () -> Unit,
    modifier: Modifier = Modifier,
    stopping: Set<String> = emptySet(),
    answeringIds: Set<String> = emptySet(),
) {
    val lineage = remember(state.cards, state.olderFinished) { TaskLineage(state) }
    LazyColumn(
        modifier = modifier.fillMaxWidth(),
        contentPadding =
        PaddingValues(
            start = DesignTokens.Spacing.lg.dp,
            end = DesignTokens.Spacing.lg.dp,
            top = DesignTokens.Spacing.sm.dp,
            bottom = DesignTokens.Spacing.xxl.dp,
        ),
        verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.lg.dp),
    ) {
        state.boardGroups().forEach { group ->
            item(key = "group-${group.column.name}") {
                TaskColumnSection(
                    group = group,
                    now = now,
                    onOpenTask = onOpenTask,
                    onStopTask = onStopTask,
                    pendings = pendings,
                    onAnswer = onAnswer,
                    lineage = lineage,
                    stopping = stopping,
                    answeringIds = answeringIds,
                )
            }
        }
        if (state.olderFinished.isNotEmpty() || state.moreFinished) {
            item(key = "older-header") {
                TaskSectionHeader(
                    text = "更早的已结束任务",
                    count = if (state.olderFinished.isEmpty()) null else state.olderFinished.size,
                )
            }
            items(state.olderFinished, key = { "older-${it.taskId}" }) { card ->
                TaskCardView(
                    card = card,
                    now = now,
                    onOpen = { onOpenTask(card.taskId) },
                    kinship = lineage.kinship(card),
                    onStopLeftover = { onStopTask(card.taskId) },
                    stopping = card.taskId in stopping,
                )
            }
            if (state.canPageFinished) {
                item(key = "older-more") {
                    CapsuleButton(text = "翻更早的", onClick = onLoadOlder)
                }
            }
        }
    }
}

/**
 * 卡详情(整页):说明与元信息、在跑或排队的卡上的「停止」、等放行时的放行条、全部步进(旧 → 新,
 * 带 call_id 的可点开全文)、经手记录。点开时取整份(GetTask,流上只有最近 20 步);取到之前先用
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
    /** 点「由…派出」与「它派出的」那几行:进那件的详情 */
    onOpenTask: (String) -> Unit = {},
    answering: Boolean = false,
    /** 是不是最上面那页:一步的全文与本地提示只有它出(一叠详情共用一份状态) */
    onTop: Boolean = true,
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
                title = card?.instruction?.ifBlank { taskId } ?: taskId,
                onBack = onBack,
            )
            if (card == null) {
                Text(
                    text = if (loadFailed) "读不出这件任务的详情。" else "读取中…",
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
                        onStop = { model.stop(taskId) },
                        onOpenStep = { callId -> model.openStep(taskId, callId) },
                        modifier = Modifier.weight(1f),
                        kinship = lineage.kinship(card),
                        onOpenTask = onOpenTask,
                        stopping = taskId in stopping,
                        answering = answering,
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
) {
    LazyColumn(
        modifier = modifier.fillMaxWidth(),
        contentPadding =
        PaddingValues(
            start = DesignTokens.Spacing.lg.dp,
            end = DesignTokens.Spacing.lg.dp,
            top = DesignTokens.Spacing.xs.dp,
            bottom = DesignTokens.Spacing.xxl.dp,
        ),
        verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
    ) {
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
                kinship.waitingLine?.let {
                    Spacer(Modifier.height(DesignTokens.Spacing.xs.dp))
                    TaskKinshipLine(it)
                }
                if (kinship.leftoverLine != null) {
                    Spacer(Modifier.height(DesignTokens.Spacing.sm.dp))
                    key(card.taskId) { TaskLeftover(kinship, onStop, stopping = stopping) }
                }
                if (card.hasUsage()) {
                    Spacer(Modifier.height(DesignTokens.Spacing.xs.dp))
                    Text(text = taskUsageLine(card.usage), style = VelaType.caption, color = VelaColors.textTertiary)
                }
                if (isUnfinished(card.column) && onStop != null) {
                    Spacer(Modifier.height(DesignTokens.Spacing.sm.dp))
                    Row(horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
                        val stopStep = key(card.taskId) { rememberTwoStep() }
                        StopTwice(step = stopStep, enabled = !stopping, onStop = onStop, icon = MaterialSymbols.StopCircle) { press ->
                            CapsuleButton(text = "停止这件任务", onClick = press, enabled = !stopping, icon = MaterialSymbols.StopCircle)
                        }
                    }
                }
                if (pendingApproval != null && onAnswerApproval != null && pendingApproval.taskId == card.taskId) {
                    Spacer(Modifier.height(DesignTokens.Spacing.sm.dp))
                    TaskApprovalBar(request = pendingApproval, now = now, onAnswer = onAnswerApproval, answering = answering)
                }
            }
        }
        // 整份还没到、流上的卡又只带了部分步进:说一声(取不到就照实说)
        if (!loadedFull && card.stepsList.size < card.stepCount) {
            item(key = "loading-steps") {
                Text(
                    text = if (loadFailed) "整份没取到,这里只有流上最近的步骤。" else "正在取全部步骤…",
                    style = VelaType.caption,
                    color = VelaColors.textTertiary,
                )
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
        item(key = "steps-header") {
            TaskSectionHeader(text = "步骤", count = card.stepCount)
        }
        if (card.stepsList.isEmpty()) {
            item(key = "steps-empty") {
                Text(text = "还没有步骤。", style = VelaType.caption, color = VelaColors.textTertiary)
            }
        }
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
