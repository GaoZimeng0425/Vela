package com.gaozimeng.vela.android.ui.nav

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.imePadding
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.testTag
import com.gaozimeng.vela.android.Page
import com.gaozimeng.vela.android.approvals.ApprovalNotice
import com.gaozimeng.vela.android.approvals.ApprovalState
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.ApprovalRequest
import com.gaozimeng.vela.android.questions.QuestionActions
import com.gaozimeng.vela.android.questions.QuestionView
import com.gaozimeng.vela.android.ui.ApprovalRoom
import com.gaozimeng.vela.android.ui.ApprovalStack
import com.gaozimeng.vela.android.ui.FoldedLine
import com.gaozimeng.vela.android.ui.QuestionStack
import com.gaozimeng.vela.android.ui.components.BottomPanel
import com.gaozimeng.vela.android.ui.components.pullResist
import com.gaozimeng.vela.android.ui.theme.PROGRESS_THRESHOLD
import com.gaozimeng.vela.android.ui.theme.velaSpatial

/**
 * 放行到哪一页都看得见、答得了(docs/design/approval-card.md「手机上的放行卡」):对话页自己在输入条上方摆着那一叠;
 * 停在别的页上时,同一叠([ApprovalStack])从屏幕底升起来,答完、停够结局那句话再落下去。
 */

/**
 * 停在 [page] 上时,已经挂在自己那张任务卡上的那些放行(编号):不在底部再出一遍。
 * 看板与详情上一件任务一次只挂一张(最早的那张),同一件任务后面的照样从底部出。
 * 看板上不挂在任何任务卡上的(主 Agent 自己在问的),面板的「等你」里摆着,也算。
 * [onBoard] 是看板上有卡的任务号,[known] 是详情页拿得出卡的任务号(还在读取的不算)。
 */
internal fun approvalsOnOwnCards(
    page: Page,
    pending: List<ApprovalRequest>,
    onBoard: Set<String>,
    known: Set<String>,
): Set<String> {
    val firsts = pending.distinctBy { it.taskId }
    return when (page) {
        is Page.Board -> firsts.filter { it.taskId in onBoard } + pending.filter { it.taskId !in onBoard }
        is Page.TaskDetail -> firsts.filter { it.taskId == page.taskId && it.taskId in known }
        else -> emptyList()
    }.mapTo(HashSet()) { it.requestId }
}

/** 这一页自己就有那一叠(对话页),或者根本没连着 Mac(还没配对):底部不出 */
internal fun hasOwnApprovals(page: Page): Boolean =
    when (page) {
        Page.Loading, Page.Start, is Page.Chat -> true
        Page.Scan, is Page.Status, is Page.Board, is Page.TaskDetail, is Page.Conversations -> false
    }

/**
 * 底部那一叠要出的:挂着的去掉已经在自己卡上的([onCards]);结局只留 [shown] 里出过的那几张
 * (在卡上答掉的,卡自己会变,不再从底部冒一句)。
 */
internal fun ApprovalState.forDock(
    onCards: Set<String>,
    shown: Set<String>,
): ApprovalState =
    copy(
        pending = pending.filter { it.requestId !in onCards },
        held = held.filter { it.card.requestId !in onCards },
        endings = endings.filter { it.resolved.requestId in shown },
    )

/** 底部那一叠。[state] 已经去掉了挂在自己卡上的;[visible] 为假(回到对话页)时落下去 */
@Composable
internal fun ApprovalDock(
    state: ApprovalState,
    visible: Boolean,
    answeringIds: Set<String>,
    notice: ApprovalNotice?,
    onAnswer: (String, ApprovalDecision) -> Unit,
    onDismissNotice: () -> Unit,
    modifier: Modifier = Modifier,
    /** 从通知点进来的那张,亮一亮 */
    highlightId: String? = null,
    now: Long = System.currentTimeMillis(),
    /** 现在能出的问卡(有放行在等时是 null),同一块面板里出 */
    question: QuestionView? = null,
    questionActions: QuestionActions? = null,
) {
    val hasApprovals = state.pending.isNotEmpty() || state.held.isNotEmpty() || state.endings.isNotEmpty() || notice != null
    val wanted = visible && (hasApprovals || question != null)
    // 往下落的时候状态里多半已经空了:留着最后的样子落完
    val last = remember { LastShown() }
    if (wanted) {
        last.state = state
        last.notice = notice
        last.question = question
    }
    val risen by animateFloatAsState(if (wanted) 1f else 0f, velaSpatial(), PROGRESS_THRESHOLD, label = "approvalDock")
    if (!wanted && risen <= 0f) return

    // 垫起键盘的高度;不替人收键盘,打到一半的字还在
    BoxWithConstraints(modifier.fillMaxSize().imePadding(), contentAlignment = Alignment.BottomCenter) {
        // 键盘升着时上面已经不剩多少,整块都给它
        val typing = WindowInsets.ime.getBottom(LocalDensity.current) > 0
        val tallest = if (typing) maxHeight else maxHeight * DOCK_MAX_FRACTION
        BottomPanel(
            // 面板自己的地方接住点击,不漏给底下的页
            // 它要答,拖不走:往下拉只跟一点就弹回
            modifier = Modifier.pullResist().pointerInput(Unit) { detectTapGestures {} }.testTag("approval-dock"),
            risen = { risen },
        ) {
            ApprovalRoom(
                ids = last.state.pending.map { it.requestId },
                talking = false,
                modifier = Modifier.heightIn(max = tallest),
                foldWhileTyping = true,
            ) {
                ApprovalStack(
                    state = last.state,
                    answeringIds = answeringIds,
                    onAnswer = onAnswer,
                    onDismissNotice = onDismissNotice,
                    notice = last.notice,
                    highlightId = highlightId,
                    now = now,
                )
                val asking = last.question
                if (asking != null && questionActions != null) {
                    DockedQuestion(asking, questionActions, typing, highlightId, now)
                }
            }
        }
    }
}

/** 在别的页上正打着字时来的提问收成一行,不压住那页的输入框与「发出」;字打在卡自己的输入行里时不收 */
@Composable
private fun DockedQuestion(
    asking: QuestionView,
    actions: QuestionActions,
    typing: Boolean,
    highlightId: String?,
    now: Long,
) {
    var answering by remember { mutableStateOf(false) }
    if (typing && !answering && !asking.sending && asking.state.pending != null) {
        val focus = LocalFocusManager.current
        val keyboard = LocalSoftwareKeyboardController.current
        val putKeyboardAway = {
            focus.clearFocus()
            keyboard?.hide()
            Unit
        }
        FoldedLine("Vela 在等你回答,收起键盘再看", putKeyboardAway, "question-folded")
    } else {
        QuestionStack(asking, actions, Modifier.onFocusChanged { answering = it.hasFocus }, highlightId, now)
    }
}

private class LastShown {
    var state = ApprovalState()
    var notice: ApprovalNotice? = null
    var question: QuestionView? = null
}

/** 那一叠最高占屏幕的这么多:上面总露得出原来那一页 */
private const val DOCK_MAX_FRACTION = 0.7f
