package com.gaozimeng.vela.android.service

import com.gaozimeng.vela.android.proto.TaskColumn
import com.gaozimeng.vela.android.proto.TaskStep
import com.gaozimeng.vela.android.tasks.TaskState
import com.gaozimeng.vela.android.ui.card
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** 常驻那条通知写什么:在做几件、哪一件、当前这一步;最快一秒一次,没变不发 */
@OptIn(ExperimentalCoroutinesApi::class)
class WatchProgressTest {
    private fun step(detail: String) = TaskStep.newBuilder().setSeq(1).setAction("终端").setDetail(detail).build()

    @Test
    fun nothingRunningIsQuiet() {
        val done = card("t1", TaskColumn.TASK_COLUMN_COMPLETED, "完成", "整理", "desktop")
        assertNull(watcherProgress(TaskState(cards = listOf(done))))
    }

    @Test
    fun itCountsAndShowsTheLatestRunningOneWithItsStep() {
        val a = card("t1", TaskColumn.TASK_COLUMN_RUNNING, "进行中", "整理下载", "desktop")
        val b =
            card("t2", TaskColumn.TASK_COLUMN_RUNNING, "进行中", "跑一遍测试", "desktop")
                .toBuilder()
                .addSteps(step("swift test"))
                .build()

        val progress = watcherProgress(TaskState(cards = listOf(a, b)))!!

        assertEquals("在做 2 件", progress.title)
        assertEquals("跑一遍测试 · 终端 swift test", progress.text)
    }

    @Test
    fun pacedKeepsTheLatestAndSkipsRepeats() =
        runTest {
            val seen = mutableListOf<Pair<Long, Int>>()
            flow {
                emit(1)
                delay(100)
                emit(2)
                delay(100)
                emit(3)
                delay(2_000)
                emit(3)
                delay(2_000)
            }.paced(1_000).toList().forEach { seen += currentTime to it }

            val values = seen.map { it.second }
            assertEquals(listOf(1, 3), values)
        }
}
