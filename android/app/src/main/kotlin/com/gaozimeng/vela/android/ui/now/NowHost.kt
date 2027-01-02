package com.gaozimeng.vela.android.ui.now

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.gaozimeng.vela.android.approvals.ApprovalState
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.tasks.TaskBoardModel
import com.gaozimeng.vela.android.tasks.answeredTasks
import com.gaozimeng.vela.android.ui.TaskNoticeBar
import com.gaozimeng.vela.android.ui.components.DragSheet
import com.gaozimeng.vela.android.ui.components.dragSheet
import com.gaozimeng.vela.android.ui.components.rememberSheetState
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType

/**
 * 「现在」条与面板接到对话页上:[content] 是对话页,拿到的 bar 摆在输入框上方,covered 说面板盖着它
 * (听写该停)。面板盖在对话页上、不另成一页:点一件进详情再回来,面板还开着。
 */
@Composable
internal fun NowHost(
    tasks: TaskBoardModel,
    open: Boolean,
    onOpen: () -> Unit,
    onClose: () -> Unit,
    onOpenTask: (String) -> Unit,
    /** 在等的、点过放行还能撤回的、刚结束的放行 */
    approvals: ApprovalState,
    answeringIds: Set<String>,
    onAnswer: (String, ApprovalDecision) -> Unit,
    /** 连不上:条上写停在几点的进度 */
    offline: Boolean,
    /** 是不是最上面那页 */
    onTop: Boolean,
    modifier: Modifier = Modifier,
    now: Long = System.currentTimeMillis(),
    content: @Composable (bar: @Composable () -> Unit, covered: Boolean) -> Unit,
) {
    val state by tasks.tasks.collectAsStateWithLifecycle()
    val notice by tasks.notice.collectAsStateWithLifecycle()
    val stopping by tasks.stopping.collectAsStateWithLifecycle()
    val pendings = approvals.pending
    val holds = approvals.held
    val sheet = rememberSheetState(open)
    val focus = LocalFocusManager.current
    LaunchedEffect(open) { if (open) focus.clearFocus() }
    // 与这一帧的卡一起算出来:晚一帧条会闪一下
    val past = remember { Answered() }
    val answered =
        remember(state.cards, pendings, holds, approvals.endings) {
            val ended = approvals.endings.map { it.resolved.taskId }
            answeredTasks(past.ids, state.cards, pendings, holds.map { it.card }, ended).also { past.ids = it }
        }
    val line = rememberNowLine(state.cards, pendings, offline, answered)

    Box(modifier.fillMaxSize().onSizeChanged { sheet.height = (it.height * HEIGHT_FRACTION).toInt() }) {
        Box(if (open) Modifier.clearAndSetSemantics {} else Modifier) {
            content(
                { NowBar(line = line, onOpen = onOpen, modifier = Modifier.dragSheet(sheet, open, onOpen, onClose)) },
                open,
            )
        }
        DragSheet(
            state = sheet,
            open = open,
            onOpen = onOpen,
            onClose = onClose,
            onTop = onTop,
            heightFraction = HEIGHT_FRACTION,
            grabTag = "now-grab",
            panelTag = "now-panel",
            header = { Text(text = "现在", style = VelaType.title, color = VelaColors.primary) },
        ) {
            Box(Modifier.weight(1f).fillMaxWidth()) {
                NowList(
                    state = state,
                    now = now,
                    onOpenTask = onOpenTask,
                    onStopTask = tasks::stop,
                    offline = offline,
                    onLoadOlder = tasks::loadOlderFinished,
                    pendings = pendings,
                    holds = holds,
                    answered = answered,
                    onAnswer = { request, decision -> onAnswer(request.requestId, decision) },
                    loose = approvals.withoutCards(state.cards.mapTo(HashSet()) { it.taskId }),
                    onAnswerLoose = onAnswer,
                    stopping = stopping,
                    answeringIds = answeringIds,
                )
                notice?.takeIf { onTop && open }?.let {
                    TaskNoticeBar(notice = it, onDismiss = tasks::dismissNotice, modifier = Modifier.align(Alignment.BottomCenter))
                }
            }
        }
    }
}

/** 任务不在 [onBoard] 里的那些放行 */
private fun ApprovalState.withoutCards(onBoard: Set<String>): ApprovalState =
    copy(
        pending = pending.filter { it.taskId !in onBoard },
        held = held.filter { it.card.taskId !in onBoard },
        endings = endings.filter { it.resolved.taskId !in onBoard },
    )

/** 面板最高占屏幕这么多:上面露得出原来那一页 */
private const val HEIGHT_FRACTION = 0.85f

private class Answered {
    var ids: Set<String> = emptySet()
}
