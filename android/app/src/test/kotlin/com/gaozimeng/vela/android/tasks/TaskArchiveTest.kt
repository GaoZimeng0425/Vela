package com.gaozimeng.vela.android.tasks

import com.gaozimeng.vela.android.net.taskCard
import com.gaozimeng.vela.android.proto.TaskColumn
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test

/** 存进手机的任务卡:只留最近的已结束卡,不留「进行中」与翻页的游标 */
class TaskArchiveTest {
    private fun finished(id: String) = taskCard(id, column = TaskColumn.TASK_COLUMN_COMPLETED, label = "完成")

    @Test
    fun onlyTheLatestFinishedCardsAreKept() {
        val state =
            TaskState(
                cards = listOf(finished("a"), taskCard("running"), finished("b"), finished("c")),
                moreFinished = true,
                finishedCursor = "cursor",
            )

        val saved = taskStateFromArchive(state.toArchive(limit = 2))

        assertEquals(listOf("b", "c"), saved.cards.map { it.taskId })
        assertFalse("旧游标作废了,翻不了", saved.canPageFinished)
    }
}
