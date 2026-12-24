package com.gaozimeng.vela.android.tasks

import com.gaozimeng.vela.android.net.snapshotEvent
import com.gaozimeng.vela.android.net.taskCard
import com.gaozimeng.vela.android.net.updatedEvent
import com.gaozimeng.vela.android.proto.ListFinishedTasksReply
import com.gaozimeng.vela.android.proto.TaskCard
import com.gaozimeng.vela.android.proto.TaskColumn
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * 看板状态的归约,对着契约(tasks.proto 的注释)钉住:快照整份替换、updated 按 task_id 覆盖、
 * 只收 version 更大的;翻页插更早的一批;看板的分组次序与列名。
 */
class TaskStateTest {
    /** 快照整份替换:手里的换成快照那份,翻出去的更早已结束卡也清掉 */
    @Test
    fun aSnapshotReplacesEverything() {
        val state =
            TaskState(
                cards = listOf(taskCard("old", column = TaskColumn.TASK_COLUMN_RUNNING)),
                olderFinished = listOf(taskCard("paged", column = TaskColumn.TASK_COLUMN_COMPLETED, label = "完成")),
                olderMore = true,
                finishedCursor = "stale",
            )

        val next =
            state.reduce(
                snapshotEvent(
                    taskCard("t1", column = TaskColumn.TASK_COLUMN_RUNNING),
                    taskCard("t2", column = TaskColumn.TASK_COLUMN_COMPLETED, label = "完成"),
                    moreFinished = true,
                    nextCursor = "c-1",
                ),
            )

        assertEquals(listOf("t1", "t2"), next.cards.map { it.taskId })
        assertEquals(true, next.moreFinished)
        assertEquals("c-1", next.finishedCursor)
        assertEquals("快照换了,翻出去的更早已结束卡清掉", emptyList<TaskCard>(), next.olderFinished)
        assertEquals(false, next.olderMore)
    }

    /** updated:version 更大才收;一样大或更小的丢掉 */
    @Test
    fun anUpdatedCardIsTakenOnlyWhenItsVersionIsNewer() {
        val base =
            TaskState().reduce(snapshotEvent(taskCard("t1", version = 5, worker = "旧的人")))

        val same =
            base.reduce(updatedEvent(taskCard("t1", version = 5, worker = "一样大")))
        assertEquals("一样大的丢掉", "旧的人", same.cards.single().worker)

        val older =
            base.reduce(updatedEvent(taskCard("t1", version = 4, worker = "更旧")))
        assertEquals("更旧的丢掉", "旧的人", older.cards.single().worker)

        val newer = base.reduce(updatedEvent(taskCard("t1", version = 6, worker = "新的人")))
        assertEquals("新的人", newer.cards.single().worker)
        assertEquals(6L, newer.cards.single().version)
    }

    /** 没见过的任务号:加上(卡不会从流上消失) */
    @Test
    fun anUnseenCardIsAppended() {
        val base = TaskState().reduce(snapshotEvent(taskCard("t1")))

        val next = base.reduce(updatedEvent(taskCard("t2", column = TaskColumn.TASK_COLUMN_DISPATCHED, label = "已派")))

        assertEquals(listOf("t1", "t2"), next.cards.map { it.taskId })
    }

    /** 翻出去的更早已结束卡接着做:回到没结束的列,挪出「更早的已结束」;又做完了也不回去 */
    @Test
    fun aResumedPagedCardMovesBackToTheBoard() {
        val done = taskCard("t0", column = TaskColumn.TASK_COLUMN_COMPLETED, label = "完成")
        val base =
            TaskState()
                .reduce(snapshotEvent(taskCard("t1")))
                .applyFinishedPage(ListFinishedTasksReply.newBuilder().addCards(done).setMore(false).build())
        val again = taskCard("t0", version = 2, column = TaskColumn.TASK_COLUMN_DISPATCHED, label = "已派")

        val next = base.reduce(updatedEvent(again.toBuilder().setRound(2).build()))

        assertEquals(listOf("t1", "t0"), next.cards.map { it.taskId })
        assertEquals(emptyList<TaskCard>(), next.olderFinished)
    }

    /** 中间那几版没收到、直接看到第二轮的结局:轮次变了,也挪出来 */
    @Test
    fun aPagedCardOfANewerRoundLeavesThePagedList() {
        val done = taskCard("t0", column = TaskColumn.TASK_COLUMN_COMPLETED, label = "完成")
        val base =
            TaskState().applyFinishedPage(ListFinishedTasksReply.newBuilder().addCards(done).setMore(false).build())

        val next = base.reduce(updatedEvent(done.toBuilder().setVersion(9).setRound(2).build()))

        assertEquals(listOf("t0"), next.cards.map { it.taskId })
        assertEquals(emptyList<TaskCard>(), next.olderFinished)
    }

    /** 翻页回来的一页里有看板上已经有的卡(接着做过、又做完的):不再进「更早的已结束」 */
    @Test
    fun aPagedReplySkipsCardsAlreadyOnTheBoard() {
        val base = TaskState().reduce(snapshotEvent(taskCard("t1")))
        val page =
            ListFinishedTasksReply
                .newBuilder()
                .addCards(taskCard("t0", column = TaskColumn.TASK_COLUMN_COMPLETED, label = "完成"))
                .addCards(taskCard("t1", column = TaskColumn.TASK_COLUMN_COMPLETED, label = "完成"))
                .setMore(false)
                .build()

        val next = base.applyFinishedPage(page)

        assertEquals(listOf("t0"), next.olderFinished.map { it.taskId })
    }

    /** 翻出去的更早已结束卡有变:替换在那里,不混进手里那批 */
    @Test
    fun anUpdateForAPagedCardStaysPaged() {
        val base =
            TaskState()
                .reduce(snapshotEvent(taskCard("t1")))
                .applyFinishedPage(
                    ListFinishedTasksReply
                        .newBuilder()
                        .addCards(taskCard("t0", column = TaskColumn.TASK_COLUMN_COMPLETED, label = "完成"))
                        .setMore(false)
                        .build(),
                )

        val next =
            base.reduce(
                updatedEvent(taskCard("t0", version = 2, column = TaskColumn.TASK_COLUMN_COMPLETED, label = "完成")),
            )

        assertEquals(listOf("t1"), next.cards.map { it.taskId })
        assertEquals(listOf("t0"), next.olderFinished.map { it.taskId })
        assertEquals(2L, next.olderFinished.single().version)
    }

    /** 翻页的一页:更早的一批插在最前,游标换新的,more 跟着回复;翻到头之后不能再翻 */
    @Test
    fun aFinishedPagePrependsOlderCards() {
        val base =
            TaskState()
                .reduce(snapshotEvent(taskCard("t1"), moreFinished = true, nextCursor = "c-1"))
        assertEquals("还没翻、快照说更早还有:翻得动", true, base.canPageFinished)

        val next =
            base.applyFinishedPage(
                ListFinishedTasksReply
                    .newBuilder()
                    .addCards(taskCard("t0a", column = TaskColumn.TASK_COLUMN_FAILED, label = "失败"))
                    .addCards(taskCard("t0b", column = TaskColumn.TASK_COLUMN_COMPLETED, label = "完成"))
                    .setMore(true)
                    .setNextCursor("c-2")
                    .build(),
            )

        assertEquals(listOf("t0a", "t0b"), next.olderFinished.map { it.taskId })
        assertEquals("上一页说还有下一页:翻得动", true, next.canPageFinished)

        val second =
            next.applyFinishedPage(
                ListFinishedTasksReply
                    .newBuilder()
                    .addCards(taskCard("t00", column = TaskColumn.TASK_COLUMN_STOPPED, label = "已停止"))
                    .setMore(false)
                    .build(),
            )
        assertEquals("再翻一页插在最前", listOf("t00", "t0a", "t0b"), second.olderFinished.map { it.taskId })
        assertEquals(false, second.olderMore)
        assertEquals("回复没给游标(more = false)时留着旧的", "c-2", second.finishedCursor)
        assertEquals("翻到头,手里的游标是旧的,不能再翻", false, second.canPageFinished)
    }

    /** 快照说没有更早的:翻不动 */
    @Test
    fun pagingIsOffWhenTheSnapshotSaysThereIsNoMore() {
        val state = TaskState().reduce(snapshotEvent(taskCard("t1")))
        assertEquals(false, state.canPageFinished)
    }

    /** 看板的分组:等放行最前,之后进行中、已派、完成、失败、已停止;空的列不出;列名用卡上的 */
    @Test
    fun boardGroupsOrderUnfinishedFirstAndLabelsComeFromCards() {
        val state =
            TaskState().reduce(
                snapshotEvent(
                    taskCard("done", column = TaskColumn.TASK_COLUMN_COMPLETED, label = "完成"),
                    taskCard("run", column = TaskColumn.TASK_COLUMN_RUNNING, label = "进行中"),
                    taskCard("wait", column = TaskColumn.TASK_COLUMN_AWAITING_APPROVAL, label = "等放行"),
                    taskCard("sent", column = TaskColumn.TASK_COLUMN_DISPATCHED, label = "已派"),
                    taskCard("fail", column = TaskColumn.TASK_COLUMN_FAILED, label = "失败"),
                    taskCard("stop", column = TaskColumn.TASK_COLUMN_STOPPED, label = "已停止"),
                ),
            )

        val groups = state.boardGroups()

        assertEquals(
            listOf(
                TaskColumn.TASK_COLUMN_AWAITING_APPROVAL,
                TaskColumn.TASK_COLUMN_RUNNING,
                TaskColumn.TASK_COLUMN_DISPATCHED,
                TaskColumn.TASK_COLUMN_COMPLETED,
                TaskColumn.TASK_COLUMN_FAILED,
                TaskColumn.TASK_COLUMN_STOPPED,
            ),
            groups.map { it.column },
        )
        assertEquals("列名用卡上的 column_label", "等放行", groups.first().label)
        assertEquals(listOf("wait"), groups.first().cards.map { it.taskId })
        assertEquals(listOf("run"), groups[1].cards.map { it.taskId })
        assertEquals(listOf("sent"), groups[2].cards.map { it.taskId })
        assertEquals(listOf("done"), groups[3].cards.map { it.taskId })
        assertEquals(listOf("fail"), groups[4].cards.map { it.taskId })
        assertEquals(listOf("stop"), groups[5].cards.map { it.taskId })
    }

    /** 列认不得的卡(UNSPECIFIED)兜底排在最后,不凭空丢卡 */
    @Test
    fun cardsInAnUnknownColumnFallToTheLastGroup() {
        val state =
            TaskState().reduce(
                snapshotEvent(
                    taskCard("run", column = TaskColumn.TASK_COLUMN_RUNNING, label = "进行中"),
                    taskCard("odd", column = TaskColumn.TASK_COLUMN_UNSPECIFIED, label = "未知"),
                ),
            )

        val groups = state.boardGroups()

        assertEquals(2, groups.size)
        assertEquals(TaskColumn.TASK_COLUMN_UNSPECIFIED, groups.last().column)
        assertEquals("未知", groups.last().label)
        assertEquals(listOf("odd"), groups.last().cards.map { it.taskId })
    }
}
