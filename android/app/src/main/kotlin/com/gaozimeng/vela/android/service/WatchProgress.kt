package com.gaozimeng.vela.android.service

import com.gaozimeng.vela.android.proto.TaskColumn
import com.gaozimeng.vela.android.tasks.TaskState
import com.gaozimeng.vela.android.tasks.currentStepText
import com.gaozimeng.vela.android.tasks.isFinished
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

/** 没有没结束的任务 = null。写最近开工的那件;都还没开工就写最近派的那件 */
internal fun watcherProgress(state: TaskState): WatcherProgress? {
    val open = state.cards.filterNot { it.column.isFinished() }
    val card = open.lastOrNull { it.column != TaskColumn.TASK_COLUMN_DISPATCHED } ?: open.lastOrNull() ?: return null
    val name = card.instruction.lineSequence().firstOrNull().orEmpty()
    val step = if (card.column == TaskColumn.TASK_COLUMN_AWAITING_APPROVAL) "等放行" else currentStepText(card)
    return WatcherProgress("在做 ${open.size} 件", listOfNotNull(name, step).joinToString(" · "))
}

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
