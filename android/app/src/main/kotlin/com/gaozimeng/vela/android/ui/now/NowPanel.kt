package com.gaozimeng.vela.android.ui.now

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.approvals.ApprovalHold
import com.gaozimeng.vela.android.approvals.ApprovalState
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.ApprovalRequest
import com.gaozimeng.vela.android.proto.TaskCard
import com.gaozimeng.vela.android.tasks.TaskLineage
import com.gaozimeng.vela.android.tasks.TaskState
import com.gaozimeng.vela.android.tasks.isFinished
import com.gaozimeng.vela.android.tasks.nowSections
import com.gaozimeng.vela.android.tasks.waitingCount
import com.gaozimeng.vela.android.ui.ApprovalStack
import com.gaozimeng.vela.android.ui.TaskCardView
import com.gaozimeng.vela.android.ui.TaskSectionHeader
import com.gaozimeng.vela.android.ui.components.CapsuleButton
import com.gaozimeng.vela.android.ui.components.EmptyStateCard
import com.gaozimeng.vela.android.ui.components.Skeleton
import com.gaozimeng.vela.android.ui.components.SkeletonBlock
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType

/**
 * 「现在」面板里的内容:「等你」「在做」「刚做完」三节,末尾是翻出来的更早已结束任务。
 * 卡与卡上的放行条、停止点两下、谁派了谁都是任务卡那一套([TaskCardView])。
 */
@Composable
internal fun NowList(
    state: TaskState,
    now: Long,
    onOpenTask: (String) -> Unit,
    onStopTask: (String) -> Unit,
    onLoadOlder: () -> Unit,
    modifier: Modifier = Modifier,
    /** 没连着 Mac:任务没取到过时写一句说明,不出骨架屏 */
    offline: Boolean = false,
    pendings: List<ApprovalRequest> = emptyList(),
    onAnswer: (ApprovalRequest, ApprovalDecision) -> Unit = { _, _ -> },
    stopping: Set<String> = emptySet(),
    answeringIds: Set<String> = emptySet(),
    holds: List<ApprovalHold> = emptyList(),
    answered: Set<String> = emptySet(),
    /** 哪张任务卡上都挂不下的放行(主 Agent 自己在问的),摆在「等你」里 */
    loose: ApprovalState = ApprovalState(),
    onAnswerLoose: (String, ApprovalDecision) -> Unit = { _, _ -> },
) {
    val hasLoose = loose.pending.isNotEmpty() || loose.held.isNotEmpty() || loose.endings.isNotEmpty()
    if (state.cards.isEmpty() && state.olderFinished.isEmpty() && !hasLoose) {
        NowBlank(state.known, offline, modifier)
        return
    }
    val lineage = remember(state.cards, state.olderFinished) { TaskLineage(state) }
    // 点过放行的那张留在原处,「撤回」不从手指底下跑掉;只是不再算进「等你」的数
    val sections =
        remember(state.cards, pendings, holds, answered) {
            nowSections(state.cards, pendings.map { it.taskId }.toSet() + holds.map { it.card.taskId } + answered)
        }
    val card: @Composable (TaskCard) -> Unit = { card ->
        val pending = pendings.firstOrNull { it.taskId == card.taskId }
        TaskCardView(
            card = card,
            now = now,
            onOpen = { onOpenTask(card.taskId) },
            onStop = if (card.column.isFinished()) null else ({ onStopTask(card.taskId) }),
            kinship = lineage.kinship(card),
            onStopLeftover = { onStopTask(card.taskId) },
            stopping = card.taskId in stopping,
            answering = pending?.requestId in answeringIds,
            pendingApproval = pending,
            hold = holds.firstOrNull { it.card.taskId == card.taskId },
            onAnswerApproval = pending?.let { request -> { decision -> onAnswer(request, decision) } },
            showUsage = false,
            answered = card.taskId in answered,
        )
    }
    LazyColumn(
        modifier = modifier.fillMaxWidth(),
        contentPadding = PaddingValues(vertical = DesignTokens.Spacing.sm.dp),
        verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
    ) {
        section(
            "等你",
            sections.waiting,
            card,
            count = waitingCount(state.cards, pendings, answered),
            extra = if (hasLoose) ({ ApprovalStack(loose, answeringIds, onAnswerLoose, onDismissNotice = {}, now = now) }) else null,
        )
        section("在做", sections.working, card)
        section("刚做完", sections.done, card)
        section("更早的", state.olderFinished, card)
        if (state.canPageFinished) {
            item(key = "older-more") { CapsuleButton(text = "翻更早的", onClick = onLoadOlder) }
        }
    }
}

/** 一节:小标题加这几张卡;空的不出。卡按任务号认,停止键的两下跟着自己那件,换节也不丢 */
private fun LazyListScope.section(
    title: String,
    cards: List<TaskCard>,
    content: @Composable (TaskCard) -> Unit,
    count: Int = cards.size,
    extra: (@Composable () -> Unit)? = null,
) {
    if (cards.isEmpty() && extra == null) return
    item(key = "header-$title") { TaskSectionHeader(text = title, count = count.takeIf { it > 0 }) }
    extra?.let { item(key = "extra-$title") { it() } }
    items(cards, key = { it.taskId }) { content(it) }
}

/** 面板空着时:取到过、确实没有任务是空白页卡片,还在取是几张收着的任务卡的骨架,没连着是一句说明 */
@Composable
private fun NowBlank(
    known: Boolean,
    offline: Boolean,
    modifier: Modifier = Modifier,
) {
    Box(modifier.fillMaxSize().padding(vertical = DesignTokens.Spacing.sm.dp), contentAlignment = Alignment.Center) {
        when {
            known ->
                EmptyStateCard(
                    icon = MaterialSymbols.Checklist,
                    text = "还没有任务。在 Mac 上派一件活,或在这里说一句让它动手,就开始了。",
                )

            offline ->
                Text(
                    text = "没连上 Mac。连上之后,任务会出现在这里。",
                    style = VelaType.body,
                    color = VelaColors.textSecondary,
                    textAlign = TextAlign.Center,
                )

            else ->
                Skeleton(
                    label = "正在取任务",
                    modifier = Modifier.fillMaxSize(),
                    spacing = DesignTokens.Spacing.sm.dp,
                ) {
                    repeat(SKELETON_CARDS) { SkeletonBlock(SkeletonCardHeight, DesignTokens.Radius.md, Modifier.fillMaxWidth()) }
                }
        }
    }
}

private const val SKELETON_CARDS = 3
private val SkeletonCardHeight = 56.dp
