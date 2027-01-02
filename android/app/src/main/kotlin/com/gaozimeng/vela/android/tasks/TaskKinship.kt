package com.gaozimeng.vela.android.tasks

import com.gaozimeng.vela.android.proto.TaskCard
import com.gaozimeng.vela.android.proto.TaskColumn

/**
 * 谁派了谁(ADR-0044):拿手里的卡按 dispatched_by 现算,不另存。上级的卡版本号只跟它自己的事件走,
 * 下级结束时上级未必有新版,所以「在等哪几件」不能由 Mac 写进上级的卡。文案、名字的清洗与截断照 Mac
 * (Sources/Vela/Chat/TaskKinship.swift)。旧的 Mac 不带这两个字段,什么都不写。
 */
data class TaskKinship(
    /** 「由…派出」;主 Agent 派的为 null */
    val dispatcherLine: String? = null,
    /** 上级在手里时可点进去的任务号 */
    val dispatcherId: String? = null,
    /** 在等的那一行;没在等为 null */
    val waitingLine: String? = null,
    /** 它派出的直接下级,按派出先后 */
    val children: List<Item> = emptyList(),
    /** 整棵里还没结束的件数 */
    val unfinishedCount: Int = 0,
    /** 自己已经结束、下面还有没做完的那一句 */
    val leftoverLine: String? = null,
) {
    /** 一件下级:状态(Mac 下发的列名)与名字 */
    data class Item(
        val taskId: String,
        val columnLabel: String,
        val name: String,
    )

    val sectionTitle: String? get() = if (children.isEmpty()) null else "它派出的 ${children.size} 件"
    val listed: List<Item> get() = children.take(LISTED_LIMIT)
    val moreLine: String? get() = if (children.size > LISTED_LIMIT) "还有 ${children.size - LISTED_LIMIT} 件" else null
    val stopLeftoverTitle: String get() = "停止这 $unfinishedCount 件…"

    /** 卡上停止图标的读屏,与 Mac 同一句 */
    val stopHint: String get() = if (unfinishedCount == 0) "停止这件任务" else "停止这件任务和它派出的 $unfinishedCount 件"

    companion object {
        val None = TaskKinship()

        /** 一行里最多写几个名字 */
        private const val NAMED_LIMIT = 2

        /** 详情那一节最多列几件 */
        private const val LISTED_LIMIT = 8

        internal fun names(cards: List<TaskCard>): String =
            cards.take(NAMED_LIMIT).joinToString("、") { taskName(it) } + if (cards.size > NAMED_LIMIT) "…" else ""
    }
}

/** 手里这批卡的家谱索引:卡没变就不用重建 */
class TaskLineage(cards: List<TaskCard>) {
    private val byId = cards.associateBy { it.taskId }
    private val childrenOf =
        cards
            .filter { it.hasDispatchedBy() && it.dispatchedBy != it.taskId }
            .sortedWith(compareBy<TaskCard> { if (it.dispatchedAtMs > 0) it.dispatchedAtMs else Long.MAX_VALUE }.thenBy { it.taskId })
            .groupBy { it.dispatchedBy }

    constructor(state: TaskState) : this(state.olderFinished + state.cards)

    /** `card` 是要写的那张(详情里可能比手里索引的新) */
    fun kinship(card: TaskCard): TaskKinship {
        val children = childrenOf[card.taskId].orEmpty()
        val unfinished = unfinishedBelow(card.taskId)
        val parentId = if (card.hasDispatchedBy() && card.dispatchedBy != card.taskId) card.dispatchedBy else null
        val parent = parentId?.let { byId[it] }
        val leftover = isFinished(card.column) && unfinished.isNotEmpty()
        return TaskKinship(
            dispatcherLine = parentId?.let { if (parent == null) "由另一件任务派出" else "由「${taskName(parent)}」派出" },
            dispatcherId = parent?.taskId,
            waitingLine = waitingLine(card, children),
            children = children.map { TaskKinship.Item(it.taskId, it.columnLabel, taskName(it)) },
            unfinishedCount = unfinished.size,
            leftoverLine =
            if (leftover) "它派出的还有 ${unfinished.size} 件没做完:${TaskKinship.names(unfinished)}" else null,
        )
    }

    private fun waitingLine(
        card: TaskCard,
        children: List<TaskCard>,
    ): String? {
        if (!card.waiting || card.column != TaskColumn.TASK_COLUMN_RUNNING) return null
        val awaited = children.filterNot { isFinished(it.column) }
        return if (awaited.isEmpty()) "等的都回来了,接着做" else "在等 ${awaited.size} 件:${TaskKinship.names(awaited)}"
    }

    /** 整棵里还没结束的,按派出先后;记号成环走到见过的为止 */
    private fun unfinishedBelow(taskId: String): List<TaskCard> {
        val seen = mutableSetOf(taskId)
        val found = mutableListOf<TaskCard>()
        var frontier = listOf(taskId)
        while (frontier.isNotEmpty()) {
            val next = frontier.flatMap { childrenOf[it].orEmpty() }.filter { seen.add(it.taskId) }
            found += next.filterNot { isFinished(it.column) }
            frontier = next.map { it.taskId }
        }
        return found.sortedWith(compareBy<TaskCard> { it.dispatchedAtMs }.thenBy { it.taskId })
    }

    private fun isFinished(column: TaskColumn): Boolean =
        column == TaskColumn.TASK_COLUMN_COMPLETED ||
            column == TaskColumn.TASK_COLUMN_FAILED ||
            column == TaskColumn.TASK_COLUMN_STOPPED
}
