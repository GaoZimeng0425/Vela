package com.gaozimeng.vela.android.tasks

import com.gaozimeng.vela.android.proto.ListFinishedTasksReply
import com.gaozimeng.vela.android.proto.TaskCard
import com.gaozimeng.vela.android.proto.TaskColumn
import com.gaozimeng.vela.android.proto.TaskEvent

/**
 * 任务看板的列表状态:手里的一批卡(快照给的那份,含没结束的与最近的已结束的)、翻出来的更早已结束卡、
 * 翻页的游标。卡直接用契约的消息(proto/vela/remote/v1/tasks.proto)——列名、失败那句、经手记录都是
 * Mac 算好下发的,手机不另存一份事实。
 *
 * 改动只经 [reduce](流上的一条事件)与 [applyFinishedPage](翻页的一页),都是纯函数。
 * 规矩照契约注释:首条 snapshot 整份替换、不与旧的合并;updated 按 task_id 覆盖、没见过的加上,
 * 但只收 version 比手里那份大的。
 */
data class TaskState(
    /**
     * 手里的一批卡,建卡先后(快照的次序,updated 原地替换、没见过的追加在尾)。
     * 快照里的已结束卡也在这里,按列分组时排在没结束的后面。
     */
    val cards: List<TaskCard> = emptyList(),
    /** 更早还有没有已结束的卡(经 ListFinished 翻) */
    val moreFinished: Boolean = false,
    /**
     * 翻已结束卡的游标:快照给的 next_cursor,每翻一页换成回复里的 next_cursor,
     * 原样交回 ListFinished,不解析。
     */
    val finishedCursor: String = "",
    /** 翻出来的更早已结束卡,旧 → 新(每翻一页,更早的一批插在最前) */
    val olderFinished: List<TaskCard> = emptyList(),
    /** 更早的还有没有(最后一次翻页的 more) */
    val olderMore: Boolean = false,
) {
    /**
     * 还翻不翻得动:有游标,并且要么还没翻过、快照说更早还有,要么上一页说还有下一页。
     * 翻到头(more = false)之后游标留在手里是旧的,不能再拿去翻。
     */
    val canPageFinished: Boolean
        get() = finishedCursor.isNotEmpty() && ((olderFinished.isEmpty() && moreFinished) || olderMore)
}

/** 把流上的一条事件应用在状态上,返回新状态 */
fun TaskState.reduce(event: TaskEvent): TaskState =
    when (event.kindCase) {
        // 整份替换:重开流后手里以服务端为准;翻出去的更早已结束卡一并清掉
        // (旧游标作废,再翻要从新快照的 next_cursor 起)
        TaskEvent.KindCase.SNAPSHOT -> {
            val snapshot = event.snapshot
            copy(
                cards = snapshot.cardsList,
                moreFinished = snapshot.moreFinished,
                finishedCursor = snapshot.nextCursor,
                olderFinished = emptyList(),
                olderMore = false,
            )
        }

        TaskEvent.KindCase.UPDATED -> applyCard(event.updated)

        TaskEvent.KindCase.KIND_NOT_SET -> this
    }

/** 一张卡的整份:按 task_id 覆盖,没见过的加上;只收 version 比手里那份大的(重复或过时的丢掉) */
private fun TaskState.applyCard(card: TaskCard): TaskState {
    val i = cards.indexOfFirst { it.taskId == card.taskId }
    if (i >= 0) {
        if (card.version <= cards[i].version) return this
        return copy(
            cards = buildList(cards.size) {
                addAll(cards)
                set(i, card)
            },
        )
    }
    // 翻出去的更早已结束卡也会变:补记的替换在那里,别让它混进手里那批;接着做了新的一轮(或回到没结束的列)的挪回看板
    val j = olderFinished.indexOfFirst { it.taskId == card.taskId }
    if (j >= 0) {
        if (card.version <= olderFinished[j].version) return this
        if (!card.column.isFinished() || card.round > olderFinished[j].round) {
            return copy(cards = cards + card, olderFinished = olderFinished.filterNot { it.taskId == card.taskId })
        }
        return copy(
            olderFinished = buildList(olderFinished.size) {
                addAll(olderFinished)
                set(j, card)
            },
        )
    }
    // 没见过的就加上(契约:卡不会从流上消失,只有重开流换 snapshot 时手里才会变少)
    return copy(cards = cards + card)
}

internal fun TaskColumn.isFinished(): Boolean =
    this == TaskColumn.TASK_COLUMN_COMPLETED ||
        this == TaskColumn.TASK_COLUMN_FAILED ||
        this == TaskColumn.TASK_COLUMN_STOPPED

/** 翻页的一页:更早的一批(旧 → 新)插到最前,游标换成回复里的(more = false 时不给,留着旧的) */
fun TaskState.applyFinishedPage(reply: ListFinishedTasksReply): TaskState {
    // 看板上已经有的(接着做过的)以看板那份为准,不在「更早的已结束」里再出一张
    val onBoard = cards.map { it.taskId }.toSet()
    return copy(
        olderFinished = reply.cardsList.filterNot { it.taskId in onBoard } + olderFinished,
        olderMore = reply.more,
        finishedCursor = reply.nextCursor.ifEmpty { finishedCursor },
    )
}

/** 看板上的一组:一列的卡;列名用卡上的 column_label(Mac 下发,手机不另写一份) */
data class TaskColumnGroup(
    val column: TaskColumn,
    val label: String,
    val cards: List<TaskCard>,
)

/**
 * 看板的分组与次序:等放行在最前,之后进行中、已派(没结束的在前),再是完成、失败、已停止;
 * 空的列不出(列名跟着卡走,一列没有卡也就没有名字)。翻出来的更早已结束卡不进列,
 * 看板末尾单独一节。列认不得的卡(UNSPECIFIED)兜底排在最后,免得凭空丢卡。
 */
fun TaskState.boardGroups(): List<TaskColumnGroup> {
    val order =
        listOf(
            TaskColumn.TASK_COLUMN_AWAITING_APPROVAL,
            TaskColumn.TASK_COLUMN_RUNNING,
            TaskColumn.TASK_COLUMN_DISPATCHED,
            TaskColumn.TASK_COLUMN_COMPLETED,
            TaskColumn.TASK_COLUMN_FAILED,
            TaskColumn.TASK_COLUMN_STOPPED,
        )
    val groups = mutableListOf<TaskColumnGroup>()
    val leftover = mutableListOf<TaskCard>()
    for (column in order) {
        val inColumn = cards.filter { it.column == column }
        if (inColumn.isNotEmpty()) {
            groups += TaskColumnGroup(column, inColumn.first().columnLabel, inColumn)
        }
    }
    cards.filterTo(leftover) { it.column == TaskColumn.TASK_COLUMN_UNSPECIFIED }
    if (leftover.isNotEmpty()) {
        groups += TaskColumnGroup(TaskColumn.TASK_COLUMN_UNSPECIFIED, leftover.first().columnLabel, leftover)
    }
    return groups
}
