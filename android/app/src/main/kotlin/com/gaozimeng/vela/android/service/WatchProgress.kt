package com.gaozimeng.vela.android.service

import com.gaozimeng.vela.android.proto.ApprovalRequest
import com.gaozimeng.vela.android.tasks.TaskState
import com.gaozimeng.vela.android.tasks.answeredTasks
import com.gaozimeng.vela.android.tasks.isFinished
import com.gaozimeng.vela.android.tasks.nowLine
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.conflate
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.flow

/** 常驻通知上的进度:在做几件、哪一件走到哪一步。只写走过的,不给百分比 */
data class WatcherProgress(
    val title: String,
    val text: String,
)

/** 写哪件、叫什么、走到哪一步都和「现在」条同一套取法([nowLine]);没有没结束的任务 = null */
internal fun watcherProgress(
    state: TaskState,
    keep: String? = null,
    answered: Set<String> = emptySet(),
): WatcherProgress? {
    val line = nowLine(state.cards, emptyList(), keep = keep, answered = answered) ?: return null
    val open = state.cards.count { !it.column.isFinished() }
    return WatcherProgress("在做 $open 件", "${line.title} · ${line.detail}")
}

/** 记着正盯着哪件、哪些点过放行:几件一起在做时通知也不每秒来回换 */
internal class WatcherLine(
    private val now: () -> Long = System::currentTimeMillis,
) {
    private var focus: String? = null
    private var since = 0L
    private var answered = emptySet<String>()

    /** [pending] 是流上在等的几张,[committed] 是其中用户已经点过的编号 */
    fun of(
        state: TaskState,
        pending: List<ApprovalRequest> = emptyList(),
        committed: Set<String> = emptySet(),
    ): WatcherProgress? {
        val (held, waiting) = pending.partition { it.requestId in committed }
        answered = answeredTasks(answered, state.cards, waiting, held)
        if (now() - since >= FOCUS_MS) focus = null
        val line = nowLine(state.cards, emptyList(), keep = focus, answered = answered)
        if (line != null && line.taskId != focus) {
            focus = line.taskId
            since = now()
        }
        return watcherProgress(state, focus, answered)
    }
}

private const val FOCUS_MS = 5_000L

/** 最快 [intervalMs] 出一个,中间的只留最新的,和上一个一样的不出 */
internal fun <T> Flow<T>.paced(intervalMs: Long): Flow<T> {
    val latest = conflate()
    return flow {
        latest.collect {
            emit(it)
            delay(intervalMs)
        }
    }.distinctUntilChanged()
}
